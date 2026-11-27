import Foundation

/// 运行时执行错误
public enum RuntimeExecutionError: Error, LocalizedError {
    case binaryNotFound(String)
    case commandFailed(String, Int32, String)
    case timedOut(String, TimeInterval)
    case sessionBlocked(String)

    public var errorDescription: String? {
        switch self {
        case .binaryNotFound(let name):
            return "未找到可执行文件 `\(name)`，请先安装或在 PATH 中配置"
        case .commandFailed(let cmd, let code, let stderr):
            return "命令 `\(cmd)` 执行失败 (exit=\(code))：\(stderr)"
        case .timedOut(let cmd, let seconds):
            return "命令 `\(cmd)` 超过 \(Int(seconds)) 秒未完成，已终止"
        case .sessionBlocked(let botName):
            return "Bot「\(botName)」正在等待你处理，请在对话中回应或打开终端"
        }
    }
}

/// 基于 herdr-core（hc）的 Agent 会话运行时：状态完全来自 herdr（程序上报的 OSC 7501），
/// 以独立 HC_SESSION 与用户自己的 hc 会话隔离
public final class HerdrCoreRuntime: @unchecked Sendable {
    public static let coreSessionName = "agentbot"
    static let bundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"
    /// AgentBot 启动的终端都带此标签，便于订阅事件
    public static let terminalLabel = "agentbot=1"

    private static let defaultTailLines = 80
    private static let controlCommandTimeout: TimeInterval = 15
    /// 启动后等待 Agent 就绪的最长时间
    private static let sessionReadyWaitSeconds: TimeInterval = 10
    private static let sessionReadyPollMillis: UInt64 = 300
    /// 不上报状态的程序（如 Codex）只能估计启动时间
    private static let unreportedStartupWaitSeconds: TimeInterval = 4

    private let bundledHCPath: String?
    private let hcCandidatePaths: [String]?

    public init(
        bundledHCPath: String? = HerdrCoreRuntime.defaultBundledHCPath(),
        hcCandidatePaths: [String]? = nil
    ) {
        self.bundledHCPath = bundledHCPath
        self.hcCandidatePaths = hcCandidatePaths
    }

    public static func defaultBundledHCPath(bundleURL: URL = Bundle.main.bundleURL) -> String? {
        guard bundleURL.pathExtension == "app" else { return nil }
        return bundleURL.appendingPathComponent(bundledHCRelativePath).path
    }

    public func resolveHCBinary(fileManager: FileManager = .default) -> String? {
        if let bundledHCPath, fileManager.isExecutableFile(atPath: bundledHCPath) {
            return bundledHCPath
        }
        if let explicit = hcCandidatePaths {
            return explicit.first { fileManager.isExecutableFile(atPath: $0) }
        }
        return ProcessRunner.findExecutable("hc", fileManager: fileManager)
    }

    public func isAvailable() -> Bool {
        resolveHCBinary() != nil
    }

    // MARK: - 会话

    /// 确保 Bot 的 Agent 在终端中运行（目录信任已由启动参数或配置预先处理）
    public func ensureSession(for bot: Bot, command: [String]) async throws {
        if await queryStatus(for: bot).state != .offline { return }
        guard !command.isEmpty else { throw RuntimeExecutionError.binaryNotFound("agent") }
        // 上次结束的同名终端会占用名字，先移除
        _ = try? runHC(["rm", bot.herdrSessionName], cwd: nil)
        let args = [
            "run", "--bg", "--name", bot.herdrSessionName, "--cwd", bot.workspacePath,
            "--no-parent", "--label", Self.terminalLabel, "--"
        ] + command
        try runHC(args, cwd: bot.workspacePath)
        await waitUntilReady(for: bot)
    }

    public func dispatch(to bot: Bot, message: String) async throws {
        do {
            try runHC(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
        } catch {
            // 正在等待用户处理（提问 / 授权 / 登录），交给界面上的处理卡片
            throw Self.isBlockedError(error) ? RuntimeExecutionError.sessionBlocked(bot.name) : error
        }
    }

    /// 回答阻塞中的提问：即使程序处于 blocked 也键入
    public func answer(bot: Bot, text: String) throws {
        try runHC(["send", "--force", bot.herdrSessionName, text], cwd: bot.workspacePath)
    }

    /// 按键（如批准 enter、拒绝 esc）
    public func pressKeys(bot: Bot, keys: [String]) throws {
        try runHC(["keys", bot.herdrSessionName] + keys, cwd: bot.workspacePath)
    }

    /// 结束 Bot 的 Agent 并移除终端
    public func stop(bot: Bot) {
        _ = try? runHC(["kill", bot.herdrSessionName], cwd: nil)
        _ = try? runHC(["rm", bot.herdrSessionName], cwd: nil)
    }

    public func queryStatus(for bot: Bot) async -> BotRuntimeStatus {
        guard let output = try? runHC(["get", bot.herdrSessionName, "--json"], cwd: nil) else {
            return .offline
        }
        return Self.parseTerminalRecord(Data(output.utf8))
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        let count = lines > 0 ? lines : Self.defaultTailLines
        return try? runHC(["read", bot.herdrSessionName, "--lines", "\(count)"], cwd: nil)
    }

    public func attachShellCommand(for bot: Bot) -> String {
        let hc = resolveHCBinary() ?? "hc"
        return "HC_SESSION=\(Self.coreSessionName) '\(hc)' attach \(bot.herdrSessionName)"
    }

    /// 订阅 AgentBot 终端的状态变化：每有一行事件就回调一次涉及的终端名（无法识别时为 nil）
    public func followEvents(onEvent: @escaping @Sendable (String?) -> Void) -> Process? {
        guard let hc = resolveHCBinary() else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: hc)
        process.arguments = ["events", "--json", "--label", Self.terminalLabel]
        var env = ProcessInfo.processInfo.environment
        env["HC_SESSION"] = Self.coreSessionName
        process.environment = env
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let buffer = LineBuffer()
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            for line in buffer.append(data) {
                onEvent(Self.terminalName(inEvent: line))
            }
        }
        do {
            try process.run()
            return process
        } catch {
            return nil
        }
    }

    // MARK: - 解析

    static func terminalName(inEvent line: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
        for key in ["name", "terminal"] {
            if let value = object[key] as? String { return value }
            if let nested = object[key] as? [String: Any], let name = nested["name"] as? String { return name }
        }
        return nil
    }

    static func parseTerminalRecord(_ data: Data) -> BotRuntimeStatus {
        guard let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              record["state"] as? String == "live" else {
            return .offline
        }
        let status = record["status"] as? [String: Any]
        let word = (status?["state"] as? String) ?? (record["status"] as? String)
        let message = (status?["msg"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        switch word?.lowercased() {
        case "working":
            return BotRuntimeStatus(state: .working, message: message)
        case "blocked":
            let kind = (status?["kind"] as? String).flatMap(BotBlockedPrompt.Kind.init(rawValue:)) ?? .unknown
            return BotRuntimeStatus(state: .blocked, blocked: BotBlockedPrompt(kind: kind, message: message), message: message)
        case nil:
            // 程序不上报状态（如 Codex）：herdr 只知道它在运行
            return BotRuntimeStatus(state: .running)
        default:
            return BotRuntimeStatus(state: .idle, message: message)
        }
    }

    static func isBlockedError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("\"kind\":\"blocked\"") || detail.contains("is blocked")
    }

    static func isBuildMismatchError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("is not current for core build")
            || (detail.contains("no holder") && detail.contains("server restart"))
    }

    // MARK: - 内部

    /// 等到 Agent 上报 idle / blocked 或退出；不上报状态的程序等满时限
    private func waitUntilReady(for bot: Bot) async {
        let deadline = Date().addingTimeInterval(Self.sessionReadyWaitSeconds)
        while Date() < deadline {
            switch await queryStatus(for: bot).state {
            case .idle, .blocked, .offline:
                return
            case .running:
                try? await Task.sleep(for: .seconds(Self.unreportedStartupWaitSeconds))
                return
            case .working:
                try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
            }
        }
    }

    @discardableResult
    private func runHC(_ arguments: [String], cwd: String?, allowServerRestartRetry: Bool = true) throws -> String {
        guard let hc = resolveHCBinary() else {
            throw RuntimeExecutionError.binaryNotFound("hc")
        }
        let env = ["HC_SESSION": Self.coreSessionName]
        do {
            return try ProcessRunner.run(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
        } catch {
            guard allowServerRestartRetry, Self.isBuildMismatchError(error) else { throw error }
            _ = try? ProcessRunner.run(
                executable: hc,
                arguments: ["server", "restart"],
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
            return try ProcessRunner.run(
                executable: hc,
                arguments: arguments,
                cwd: cwd,
                timeout: Self.controlCommandTimeout,
                extraEnvironment: env
            )
        }
    }
}

/// 把流式输出切成完整的行
private final class LineBuffer: @unchecked Sendable {
    private var pending = Data()
    private let lock = NSLock()

    func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        pending.append(data)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<newline]
            pending.removeSubrange(pending.startIndex...newline)
            if let text = String(data: line, encoding: .utf8), !text.isEmpty { lines.append(text) }
        }
        return lines
    }
}
