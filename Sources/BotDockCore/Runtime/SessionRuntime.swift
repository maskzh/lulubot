import Foundation

/// 底层 Agent 会话运行时协议（主实现为 herdr-core，兜底实现为本地直跑）
public protocol SessionRuntime: Sendable {
    var runtimeName: String { get }
    func isAvailable() -> Bool
    func ensureSession(for bot: Bot, launchCommand: [String]) async throws
    func dispatch(task: DispatchTask, to bot: Bot, message: String, oneShotCommand: [String]?) async throws
    func queryState(for bot: Bot) async -> BotRuntimeState
    func readTailOutput(for bot: Bot, lines: Int) async -> String?
    func attachShellCommand(for bot: Bot) -> String
}
