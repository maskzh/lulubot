import CryptoKit
import Foundation

/// herdr-core 中由 Bot 启动的编码子 Agent 终端快照
public struct SubagentTerminalInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String { name }
    public var elapsed: SubagentElapsed?
    public var name: String
    public var address: String?
    public var agentId: String
    public var parentSessionName: String?
    public var cwd: String
    public var isLive: Bool
    public var status: BotRuntimeStatus
    public var reason: String?
    public var turn: Int?

    public init(
        name: String,
        address: String? = nil,
        agentId: String,
        parentSessionName: String? = nil,
        cwd: String,
        isLive: Bool,
        status: BotRuntimeStatus,
        reason: String? = nil,
        turn: Int? = nil
    ) {
        self.name = name
        self.address = address
        self.agentId = agentId
        self.parentSessionName = parentSessionName
        self.cwd = cwd
        self.isLive = isLive
        self.status = status
        self.reason = reason
        self.turn = turn
    }
}

/// 客户端 herdr-core 轻量辅助：仅用于生成「在终端 / Rex 中打开」attach 命令与读取终端尾屏输出
/// （服务端完整的终端生命周期管理位于 Go `server/internal/runtime`）
public final class HerdrCoreRuntime: @unchecked Sendable {
    /// 默认数据目录使用的 herdr 会话空间名
    static let defaultCoreSessionName = "lulubot"
    /// 当前进程对应的 herdr 会话空间名（随 `LULUBOT_HOME` 隔离）
    public static let coreSessionName = coreSessionName(environment: ProcessInfo.processInfo.environment)

    /// herdr 会话空间按数据目录区分，防止自定义 `LULUBOT_HOME` 测试实例与默认实例共用同一守护进程
    static func coreSessionName(environment: [String: String]) -> String {
        guard let home = environment[BotStore.homeEnvName], !home.isEmpty else { return defaultCoreSessionName }
        let digest = SHA256.hash(data: Data(home.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        return "\(defaultCoreSessionName)-\(digest)"
    }

    /// .app 包内内置 herdr-core 二进制的相对路径
    static let bundledHCRelativePath = "Contents/Helpers/Herdr Core.app/Contents/MacOS/herdr-core"
    /// 读取终端尾屏时的默认行数
    private static let defaultTailLines = 80
    /// 单次 hc 控制命令的超时秒数
    static let controlCommandTimeout: TimeInterval = 15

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

    public func readTerminalOutput(name: String, lines: Int = 100) async -> String? {
        guard let hc = resolveHCBinary() else { return nil }
        let count = max(0, lines)
        return try? await ProcessRunner.runAsync(
            executable: hc,
            arguments: ["read", name, "--lines", "\(count)"],
            timeout: Self.controlCommandTimeout,
            extraEnvironment: ["HC_SESSION": Self.coreSessionName]
        )
    }

    public func readTailOutput(for bot: Bot, lines: Int = 80) async -> String? {
        let count = lines > 0 ? lines : Self.defaultTailLines
        return await readTerminalOutput(name: bot.herdrSessionName, lines: count)
    }

    public func attachShellCommand(forTerminal name: String) -> String {
        let hc = resolveHCBinary() ?? "hc"
        return "HC_SESSION=\(Self.coreSessionName) '\(hc)' attach \(name); exit"
    }

    public func attachShellCommand(for bot: Bot) -> String {
        attachShellCommand(forTerminal: bot.herdrSessionName)
    }

    /// 不经 shell 直接运行的 attach 命令（供 Rex 等直接执行 argv 的终端使用）
    public func attachArguments(forTerminal name: String) -> [String] {
        ["/usr/bin/env", "HC_SESSION=\(Self.coreSessionName)", resolveHCBinary() ?? "hc", "attach", name]
    }
}
