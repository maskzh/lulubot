import Foundation

/// 运行时执行错误
public enum RuntimeExecutionError: Error, LocalizedError {
    case binaryNotFound(String)
    case commandFailed(String, Int32, String)
    case unsupportedOneShot(AgentEngine)
    case timedOut(String, TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            return "未找到可执行文件 `\(name)`，请先安装或在 PATH 中配置"
        case .commandFailed(let cmd, let code, let stderr):
            return "命令 `\(cmd)` 执行失败 (exit=\(code))：\(stderr)"
        case .unsupportedOneShot(let engine):
            return "\(engine.displayName) 在无 herdr-core 模式下暂不支持单次执行，请先安装 herdr-core (hc)"
        case .timedOut(let cmd, let seconds):
            return "命令 `\(cmd)` 超过 \(Int(seconds)) 秒未完成，已终止"
        }
    }
}

/// 基于 herdr-core（Unix Socket + hc CLI）的主运行时实现
public final class HerdrCoreRuntime: SessionRuntime, @unchecked Sendable {
    /// 默认读取终端尾部输出行数
    private static let defaultTailLines = 80
    /// hc 控制类命令（run/send/ls/read）的超时时间（秒）
    private static let controlCommandTimeout: TimeInterval = 15

    private let socketClient: HerdrSocketClient
    private let hcBinaryPath: String?
    private let hcCandidatePaths: [String]?

    public var runtimeName: String { "herdr-core" }

    public init(
        socketClient: HerdrSocketClient = HerdrSocketClient(),
        hcBinaryPath: String? = nil,
        hcCandidatePaths: [String]? = nil
    ) {
        self.socketClient = socketClient
        self.hcBinaryPath = hcBinaryPath
        self.hcCandidatePaths = hcCandidatePaths
    }

    public func resolveHCBinary(fileManager: FileManager = .default) -> String? {
        if let explicit = hcBinaryPath, fileManager.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = hcCandidatePaths ?? [
            "\(home)/.local/bin/hc",
            "/opt/homebrew/bin/hc",
            "/usr/local/bin/hc",
            "\(home)/.cargo/bin/hc"
        ]
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    /// 会话创建与投递都依赖 hc，仅有 socket 不足以工作
    public func isAvailable() -> Bool {
        resolveHCBinary() != nil
    }

    public func ensureSession(for bot: Bot, launchCommand: [String]) async throws {
        guard let hc = resolveHCBinary() else {
            throw RuntimeExecutionError.binaryNotFound("hc")
        }
        let existing = await queryState(for: bot)
        if existing != .offline {
            return
        }
        var args = ["run", "--bg", "--name", bot.herdrSessionName]
        args.append(contentsOf: launchCommand)
        _ = try runProcess(executable: hc, arguments: args, cwd: bot.workspacePath, timeout: Self.controlCommandTimeout)
    }

    public func dispatch(
        task: DispatchTask,
        to bot: Bot,
        message: String,
        oneShotCommand: [String]?
    ) async throws {
        guard let hc = resolveHCBinary() else {
            throw RuntimeExecutionError.binaryNotFound("hc")
        }
        _ = try runProcess(
            executable: hc,
            arguments: ["send", bot.herdrSessionName, message + "\n"],
            cwd: bot.workspacePath,
            timeout: Self.controlCommandTimeout
        )
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState {
        // 优先走 Unix Socket JSON-RPC 查询
        if let response = try? socketClient.call(method: "terminal.list"),
           let state = Self.parseSessionState(fromJSON: response, sessionName: bot.herdrSessionName) {
            return state
        }

        // 回退到 hc ls
        guard let hc = resolveHCBinary(),
              let output = try? runProcess(executable: hc, arguments: ["ls"], cwd: nil, timeout: Self.controlCommandTimeout) else {
            return .offline
        }
        return Self.parseSessionState(fromLsOutput: output, sessionName: bot.herdrSessionName) ?? .offline
    }

    /// 在 JSON-RPC 返回中定位名称精确匹配的会话对象，只解析它自身的状态字段；未找到返回 nil
    static func parseSessionState(fromJSON object: Any, sessionName: String) -> BotRuntimeState? {
        if let dict = object as? [String: Any] {
            let nameKeys = ["name", "session", "id", "title"]
            if nameKeys.contains(where: { dict[$0] as? String == sessionName }) {
                let raw = ["state", "status", "agent_state"].lazy.compactMap { dict[$0] as? String }.first ?? ""
                return mapState(raw)
            }
            for value in dict.values {
                if let found = parseSessionState(fromJSON: value, sessionName: sessionName) { return found }
            }
        } else if let array = object as? [Any] {
            for value in array {
                if let found = parseSessionState(fromJSON: value, sessionName: sessionName) { return found }
            }
        }
        return nil
    }

    /// 解析 `hc ls` 文本输出：只匹配首列名称完全相等的行
    static func parseSessionState(fromLsOutput output: String, sessionName: String) -> BotRuntimeState? {
        for line in output.components(separatedBy: .newlines) {
            let columns = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard columns.first == sessionName else { continue }
            return mapState(columns.dropFirst().joined(separator: " "))
        }
        return nil
    }

    private static func mapState(_ raw: String) -> BotRuntimeState {
        if raw.localizedCaseInsensitiveContains("working") { return .working }
        if raw.localizedCaseInsensitiveContains("blocked") { return .blocked }
        return .idle
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        guard let hc = resolveHCBinary() else { return nil }
        let lineCount = lines > 0 ? lines : Self.defaultTailLines
        return try? runProcess(
            executable: hc,
            arguments: ["read", bot.herdrSessionName, "--lines", "\(lineCount)"],
            cwd: nil,
            timeout: Self.controlCommandTimeout
        )
    }

    public func attachShellCommand(for bot: Bot) -> String {
        "hc attach \(bot.herdrSessionName)"
    }
}

/// 当本机未安装 herdr-core 时的内置兜底运行时（单次 CLI 执行并自动写回 result.md）
public final class LocalFallbackRuntime: SessionRuntime, @unchecked Sendable {
    /// 单次执行 Agent 的最长等待时间（秒），超时视为失败，避免任务永远停留在运行中
    private static let oneShotTimeout: TimeInterval = 15 * 60

    public var runtimeName: String { "local-fallback" }

    public init() {}

    public func isAvailable() -> Bool { true }

    public func ensureSession(for bot: Bot, launchCommand: [String]) async throws {
        // 兜底模式按次拉起进程，无需预建会话
    }

    public func dispatch(
        task: DispatchTask,
        to bot: Bot,
        message: String,
        oneShotCommand: [String]?
    ) async throws {
        guard let cmd = oneShotCommand, !cmd.isEmpty else {
            throw RuntimeExecutionError.unsupportedOneShot(bot.engine)
        }
        let output = try runProcess(
            executable: "/usr/bin/env",
            arguments: cmd,
            cwd: bot.workspacePath,
            timeout: Self.oneShotTimeout
        )
        // 如果 Agent 尚未主动写入 result.md，则将标准输出兜底写入
        let fm = FileManager.default
        if !fm.fileExists(atPath: task.resultFilePath) {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = trimmed.isEmpty ? "任务已执行完成（无标准输出）。" : trimmed
            try fallbackText.write(toFile: task.resultFilePath, atomically: true, encoding: .utf8)
        }
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState {
        .idle
    }

    public func readTailOutput(for bot: Bot, lines: Int) async -> String? {
        nil
    }

    public func attachShellCommand(for bot: Bot) -> String {
        "cd \"\(bot.workspacePath)\" && \(bot.engine.rawValue)"
    }
}

/// 同步执行子进程并捕获输出：并发读取 stdout/stderr 防止管道写满死锁，超时则终止子进程
@discardableResult
func runProcess(executable: String, arguments: [String], cwd: String?, timeout: TimeInterval) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    if let cwd {
        process.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    }

    // 补充常见 CLI 安装路径（macOS GUI App 默认 PATH 很短）
    var env = ProcessInfo.processInfo.environment
    let extraPaths = [
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin",
        "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/share/mise/shims",
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin"
    ]
    let currentPath = env["PATH"] ?? ""
    env["PATH"] = (extraPaths + [currentPath]).filter { !$0.isEmpty }.joined(separator: ":")
    process.environment = env

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    let exited = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in exited.signal() }
    try process.run()

    let collector = OutputCollector()
    let group = DispatchGroup()
    for (handle, isStdout) in [(stdoutPipe.fileHandleForReading, true), (stderrPipe.fileHandleForReading, false)] {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = handle.readDataToEndOfFile()
            collector.set(data, isStdout: isStdout)
            group.leave()
        }
    }

    let commandLine = ([executable] + arguments).joined(separator: " ")
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        _ = exited.wait(timeout: .now() + 1)
        throw RuntimeExecutionError.timedOut(commandLine, timeout)
    }
    group.wait()

    let stdout = String(data: collector.stdout, encoding: .utf8) ?? ""
    let stderr = String(data: collector.stderr, encoding: .utf8) ?? ""
    guard process.terminationStatus == 0 else {
        throw RuntimeExecutionError.commandFailed(
            commandLine,
            process.terminationStatus,
            stderr.isEmpty ? stdout : stderr
        )
    }
    return stdout
}

/// 跨线程收集子进程输出
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var stdout = Data()
    private(set) var stderr = Data()

    func set(_ data: Data, isStdout: Bool) {
        lock.lock()
        defer { lock.unlock() }
        if isStdout { stdout = data } else { stderr = data }
    }
}
