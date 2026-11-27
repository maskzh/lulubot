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
            return "Bot「\(botName)」正在等待终端权限确认，请点击「终端」确认后重试"
        }
    }
}

/// 基于 herdr-core（hc CLI）的主运行时：优先使用 App 内置 Herdr Core.app，并以独立 HC_SESSION 隔离用户自己的会话
public final class HerdrCoreRuntime: SessionRuntime, @unchecked Sendable {
    public static let coreSessionName = "botdock"
    static let bundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"

    private static let defaultTailLines = 80
    private static let controlCommandTimeout: TimeInterval = 15
    private static let terminalLabel = "botdock=1"
    private static let sessionReadyWaitSeconds: TimeInterval = 8
    private static let sessionReadyPollMillis: UInt64 = 300

    private let bundledHCPath: String?
    private let hcCandidatePaths: [String]?

    public var runtimeName: String { "herdr-core" }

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

    public func ensureSession(for bot: Bot) async throws {
        if await queryState(for: bot) != .offline {
            await autoAcceptWorkspaceTrustIfNeeded(for: bot)
            return
        }
        let args = [
            "run", "--bg", "--name", bot.herdrSessionName, "--cwd", bot.workspacePath,
            "--no-parent", "--label", Self.terminalLabel, "--"
        ] + bot.engine.interactiveLaunchCommand
        try runHC(args, cwd: bot.workspacePath)
        await waitUntilReadyForInput(for: bot)
    }

    public func dispatch(task: DispatchTask, to bot: Bot, message: String) async throws {
        do {
            try runHC(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
        } catch {
            guard Self.isBlockedPermissionError(error) else { throw error }
            if await autoAcceptWorkspaceTrustIfNeeded(for: bot) {
                try runHC(["send", bot.herdrSessionName, message], cwd: bot.workspacePath)
                return
            }
            throw RuntimeExecutionError.sessionBlocked(bot.name)
        }
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState {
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

    // MARK: - 内部解析与自愈（工作区首次信任确认 / App 重装后守护进程 build 不一致自动重启）

    static func isWorkspaceTrustPrompt(_ screen: String) -> Bool {
        let hasQuestion = screen.contains("Do you trust the contents of this project?")
            || screen.contains("Do you trust the files in this folder?")
            || screen.contains("trust the contents of this folder")
        let hasOption = screen.contains("Yes, I trust this folder")
            || screen.contains("Yes, proceed")
        return hasQuestion && hasOption
    }

    static func isBlockedPermissionError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("\"kind\":\"blocked\"") || detail.contains("is blocked (permission)")
    }

    static func isBuildMismatchError(_ error: Error) -> Bool {
        guard case .commandFailed(_, _, let detail) = error as? RuntimeExecutionError else {
            return false
        }
        return detail.contains("is not current for core build")
            || (detail.contains("no holder") && detail.contains("server restart"))
    }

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
            if await queryState(for: bot) == .idle,
               acceptedTrust || deadline.timeIntervalSinceNow < Self.sessionReadyWaitSeconds - 1.2 {
                return
            }
            try? await Task.sleep(for: .milliseconds(Self.sessionReadyPollMillis))
        }
    }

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
            if await queryState(for: bot) == .idle,
               let latest = await readTailOutput(for: bot, lines: 40),
               !Self.isWorkspaceTrustPrompt(latest) {
                return true
            }
        }
        return true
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

/// 当未找到 herdr-core 时的本地单次 CLI 兜底运行时
public final class LocalFallbackRuntime: SessionRuntime, @unchecked Sendable {
    private static let oneShotTimeout: TimeInterval = 15 * 60

    public var runtimeName: String { "local-fallback" }

    public init() {}

    public func isAvailable() -> Bool { true }

    public func ensureSession(for bot: Bot) async throws {}

    public func dispatch(task: DispatchTask, to bot: Bot, message: String) async throws {
        let cmd = bot.engine.oneShotCommand(message: message)
        let output = try ProcessRunner.run(
            executable: "/usr/bin/env",
            arguments: cmd,
            cwd: bot.workspacePath,
            timeout: Self.oneShotTimeout
        )
        if !FileManager.default.fileExists(atPath: task.resultFilePath) {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let fallbackText = trimmed.isEmpty ? "任务已执行完成（无标准输出）。" : trimmed
            try fallbackText.write(toFile: task.resultFilePath, atomically: true, encoding: .utf8)
        }
    }

    public func queryState(for bot: Bot) async -> BotRuntimeState { .idle }

    public func readTailOutput(for bot: Bot, lines: Int) async -> String? { nil }

    public func attachShellCommand(for bot: Bot) -> String {
        "cd \"\(bot.workspacePath)\" && \(bot.engine.executableName)"
    }
}
