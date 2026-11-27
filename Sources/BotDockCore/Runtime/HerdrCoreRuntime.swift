import Foundation

/// 运行时执行错误
public enum RuntimeExecutionError: Error, LocalizedError {
    case binaryNotFound(String)
    case commandFailed(String, Int32, String)
    case unsupportedOneShot(AgentEngine)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            return "未找到可执行文件 `\(name)`，请先安装或在 PATH 中配置"
        case .commandFailed(let cmd, let code, let stderr):
            return "命令 `\(cmd)` 执行失败 (exit=\(code))：\(stderr)"
        case .unsupportedOneShot(let engine):
            return "\(engine.displayName) 在无 herdr-core 模式下暂不支持单次执行，请先安装 herdr-core (hc)"
        }
    }
}

/// 基于 herdr-core（Unix Socket + hc CLI）的主运行时实现
public final class HerdrCoreRuntime: SessionRuntime, @unchecked Sendable {
    /// 默认读取终端尾部输出行数
    private static let defaultTailLines = 80

    private let socketClient: HerdrSocketClient
    private let hcBinaryPath: String?

    public var runtimeName: String { "herdr-core" }

    public init(socketClient: HerdrSocketClient = HerdrSocketClient(), hcBinaryPath: String? = nil) {
        self.socketClient = socketClient
        self.hcBinaryPath = hcBinaryPath
    }

    public func resolveHCBinary(fileManager: FileManager = .default) -> String? {
        if let explicit = hcBinaryPath, fileManager.isExecutableFile(atPath: explicit) {
            return explicit
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.local/bin/hc",
            "/opt/homebrew/bin/hc",
            "/usr/local/bin/hc",
            "\(home)/.cargo/bin/hc"
        ]
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    public func isAvailable() -> Bool {
        resolveHCBinary() != nil || socketClient.resolveSocketPath() != nil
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
        _ = try runProcess(executable: hc, arguments: args, cwd: bot.workspacePath)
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
            cwd: bot.workspacePath
        )
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState {
        // 优先走 Unix Socket JSON-RPC 查询
        if let response = try? socketClient.call(method: "terminal.list"),
           let raw = try? JSONSerialization.data(withJSONObject: response),
           let text = String(data: raw, encoding: .utf8),
           text.contains(bot.herdrSessionName) {
            if text.localizedCaseInsensitiveContains("working") { return .working }
            if text.localizedCaseInsensitiveContains("blocked") { return .blocked }
            return .idle
        }

        // 回退到 hc ls
        guard let hc = resolveHCBinary(),
              let output = try? runProcess(executable: hc, arguments: ["ls"], cwd: nil) else {
            return .offline
        }
        let lines = output.components(separatedBy: .newlines)
        guard let matched = lines.first(where: { $0.contains(bot.herdrSessionName) }) else {
            return .offline
        }
        if matched.localizedCaseInsensitiveContains("working") { return .working }
        if matched.localizedCaseInsensitiveContains("blocked") { return .blocked }
        return .idle
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        guard let hc = resolveHCBinary() else { return nil }
        let lineCount = lines > 0 ? lines : Self.defaultTailLines
        return try? runProcess(
            executable: hc,
            arguments: ["read", bot.herdrSessionName, "--lines", "\(lineCount)"],
            cwd: nil
        )
    }

    public func attachShellCommand(for bot: Bot) -> String {
        "hc attach \(bot.herdrSessionName)"
    }
}

/// 当本机未安装 herdr-core 时的内置兜底运行时（单次 CLI 执行并自动写回 result.md）
public final class LocalFallbackRuntime: SessionRuntime, @unchecked Sendable {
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
            cwd: bot.workspacePath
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

/// 同步执行子进程并捕获输出
@discardableResult
func runProcess(executable: String, arguments: [String], cwd: String?) throws -> String {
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

    try process.run()
    process.waitUntilExit()

    let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
    let stdout = String(data: outData, encoding: .utf8) ?? ""
    let stderr = String(data: errData, encoding: .utf8) ?? ""

    guard process.terminationStatus == 0 else {
        throw RuntimeExecutionError.commandFailed(
            ([executable] + arguments).joined(separator: " "),
            process.terminationStatus,
            stderr.isEmpty ? stdout : stderr
        )
    }
    return stdout
}
