import Foundation

/// 运行时执行错误
public enum RuntimeExecutionError: Error, LocalizedError {
    case binaryNotFound(String)
    case commandFailed(String, Int32, String)
    case unsupportedOneShot(AgentEngine)
    case timedOut(String, TimeInterval)
    case sessionBlocked(String)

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
        case .sessionBlocked(let botName):
            return "Bot「\(botName)」正在等待终端权限确认，请点击「打开终端」确认后重试"
        }
    }
}

/// 基于 herdr-core（hc CLI）的主运行时：优先使用 App 内置的 Herdr Core.app，并以独立 core 会话隔离用户自己的 hc
public final class HerdrCoreRuntime: SessionRuntime, @unchecked Sendable {
    /// BotDock 专属的 herdr-core 会话名（HC_SESSION），与用户默认 core 的终端与状态互不干扰
    public static let coreSessionName = "botdock"
    /// 内置 Herdr Core.app 在 BotDock.app 中的相对路径
    static let bundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"
    /// 默认读取终端尾部输出行数
    private static let defaultTailLines = 80
    /// hc 控制类命令（run/send/get/read）的超时时间（秒）
    private static let controlCommandTimeout: TimeInterval = 15
    /// BotDock 创建的终端统一打上的标签，便于筛选与清理
    private static let terminalLabel = "botdock=1"

    private let bundledHCPath: String?
    private let hcCandidatePaths: [String]?

    public var runtimeName: String { "herdr-core" }

    /// - Parameters:
    ///   - bundledHCPath: 内置 hc 路径，默认取当前 App Bundle 内的 Herdr Core.app
    ///   - hcCandidatePaths: 内置缺失时（如 swift run 开发模式）回退查找的用户安装路径
    public init(bundledHCPath: String? = HerdrCoreRuntime.defaultBundledHCPath(), hcCandidatePaths: [String]? = nil) {
        self.bundledHCPath = bundledHCPath
        self.hcCandidatePaths = hcCandidatePaths
    }

    /// 当前进程运行在 .app 中时，返回内置 hc 的路径
    public static func defaultBundledHCPath(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        guard bundleURL.pathExtension == "app" else { return nil }
        return bundleURL.appendingPathComponent(bundledHCRelativePath).path
    }

    public func resolveHCBinary(fileManager: FileManager = .default) -> String? {
        if let bundledHCPath, fileManager.isExecutableFile(atPath: bundledHCPath) {
            return bundledHCPath
        }
        let home = fileManager.homeDirectoryForCurrentUser.path
        let candidates = hcCandidatePaths ?? [
            "\(home)/.local/bin/hc",
            "/opt/homebrew/bin/hc",
            "/usr/local/bin/hc"
        ]
        return candidates.first { fileManager.isExecutableFile(atPath: $0) }
    }

    public func isAvailable() -> Bool {
        resolveHCBinary() != nil
    }

    /// 新建会话后等待 Agent 初始化或自动确认 Bot 工作区信任的最长等待时间（秒）
    private static let sessionReadyWaitSeconds: TimeInterval = 8
    /// 轮询会话就绪状态的间隔（毫秒）
    private static let sessionReadyPollMillis: UInt64 = 300

    public func ensureSession(for bot: Bot, launchCommand: [String]) async throws {
        if await queryState(for: bot) != .offline {
            await autoAcceptWorkspaceTrustIfNeeded(for: bot)
            return
        }
        let args = ["run", "--bg", "--name", bot.herdrSessionName, "--cwd", bot.workspacePath,
                    "--no-parent", "--label", Self.terminalLabel, "--"] + launchCommand
        try runHC(args, cwd: bot.workspacePath)
        await waitUntilReadyForInput(for: bot)
    }

    public func dispatch(
        task: DispatchTask,
        to bot: Bot,
        message: String,
        oneShotCommand: [String]?
    ) async throws {
        do {
            // hc send 会粘贴文本并自动回车
            try runHC(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
        } catch {
            guard Self.isBlockedPermissionError(error) else { throw error }
            // 若阻塞在 Bot 自身工作区的首次信任弹窗，自动回车确认并重试一次
            if await autoAcceptWorkspaceTrustIfNeeded(for: bot) {
                try runHC(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
                return
            }
            throw RuntimeExecutionError.sessionBlocked(bot.name)
        }
    }

    /// 识别 CLI 首次进入 Bot 工作区时的文件夹信任确认界面（只放行信任目录弹窗，不盲目确认任意工具权限）
    static func isWorkspaceTrustPrompt(_ screen: String) -> Bool {
        let hasTrustQuestion = screen.contains("Do you trust the contents of this project?")
            || screen.contains("Do you trust the files in this folder?")
            || screen.contains("trust the contents of this folder")
        let hasTrustOption = screen.contains("Yes, I trust this folder")
            || screen.contains("Yes, proceed")
        return hasTrustQuestion && hasTrustOption
    }

    /// 判断错误是否为 `hc send` 返回的权限阻塞错误
    static func isBlockedPermissionError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("\"kind\":\"blocked\"") || detail.contains("is blocked (permission)")
    }

    /// 等待新建会话完成启动；如出现 Bot 工作区信任弹窗则自动回车确认
    private func waitUntilReadyForInput(for bot: Bot) async {
        let deadline = Date().addingTimeInterval(Self.sessionReadyWaitSeconds)
        var acceptedTrust = false
        while Date() < deadline {
            if let screen = await readTailOutput(for: bot, lines: 40),
               Self.isWorkspaceTrustPrompt(screen) {
                _ = try? runHC(["keys", bot.herdrSessionName, "enter"], cwd: bot.workspacePath)
                acceptedTrust = true
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            let state = await queryState(for: bot)
            if state == .idle {
                // 刚启动的 CLI 在进入首次信任弹窗前可能短暂处于 idle；若已确认过信任或超过 1.2s 则就绪
                if acceptedTrust || deadline.timeIntervalSinceNow < Self.sessionReadyWaitSeconds - 1.2 {
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
        }
    }

    /// 检查当前会话是否停在工作区信任弹窗；若是则发送 Enter 并等待脱离 blocked 状态
    @discardableResult
    private func autoAcceptWorkspaceTrustIfNeeded(for bot: Bot) async -> Bool {
        guard let screen = await readTailOutput(for: bot, lines: 40),
              Self.isWorkspaceTrustPrompt(screen) else {
            return false
        }
        _ = try? runHC(["keys", bot.herdrSessionName, "enter"], cwd: bot.workspacePath)
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
            let state = await queryState(for: bot)
            if state == .idle {
                if let latest = await readTailOutput(for: bot, lines: 40), !Self.isWorkspaceTrustPrompt(latest) {
                    return true
                }
            }
        }
        return true
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState {
        guard let output = try? runHC(["get", bot.herdrSessionName, "--json"], cwd: nil) else {
            return .offline
        }
        return Self.parseTerminalRecord(Data(output.utf8))
    }

    /// 解析 `hc get --json` 的终端记录：已结束视为离线；status 为程序经 OSC 7501 上报的状态，可能为空
    static func parseTerminalRecord(_ data: Data) -> BotRuntimeState {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["state"] as? String != "finished" else {
            return .offline
        }
        let status = (record["status"] as? String)
            ?? ((record["status"] as? [String: Any])?["state"] as? String)
            ?? ""
        switch status.lowercased() {
        case "working": return .working
        case "blocked": return .blocked
        default: return .idle
        }
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        let lineCount = lines > 0 ? lines : Self.defaultTailLines
        return try? runHC(["read", bot.herdrSessionName, "--lines", "\(lineCount)"], cwd: nil)
    }

    public func attachShellCommand(for bot: Bot) -> String {
        let hc = resolveHCBinary() ?? "hc"
        return "HC_SESSION=\(Self.coreSessionName) '\(hc)' attach \(bot.herdrSessionName)"
    }

    /// 判断错误是否由 App 升级/重新安装导致内置 herdr-core 二进制与运行中守护进程版本不一致引起
    static func isBuildMismatchError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("is not current for core build")
            || (detail.contains("no holder") && detail.contains("server restart"))
    }

    @discardableResult
    private func runHC(
        _ arguments: [String],
        cwd: String?,
        allowServerRestartRetry: Bool = true
    ) throws -> String {
        guard let hc = resolveHCBinary() else {
            throw RuntimeExecutionError.binaryNotFound("hc")
        }
        do {
            return try runProcess(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: ["HC_SESSION": Self.coreSessionName]
            )
        } catch {
            // App 重新安装后内置 herdr-core 的 inode/mtime 会变化，自动重启隔离的 botdock 会话守护进程后重试一次
            guard allowServerRestartRetry, Self.isBuildMismatchError(error) else {
                throw error
            }
            _ = try? runProcess(
                executable: hc,
                arguments: ["server", "restart"],
                cwd: nil,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: ["HC_SESSION": Self.coreSessionName]
            )
            return try runProcess(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: ["HC_SESSION": Self.coreSessionName]
            )
        }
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
func runProcess(
    executable: String,
    arguments: [String],
    cwd: String?,
    timeout: TimeInterval,
    extraEnvironment: [String: String] = [:]
) throws -> String {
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
    env.merge(extraEnvironment) { _, new in new }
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
