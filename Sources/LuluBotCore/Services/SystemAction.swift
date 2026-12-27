import Foundation

/// Mac 系统能力调用：涉及 macOS TCC 权限（日历 / 提醒事项 / AppleEvents / 剪贴板 / 打开应用）的操作
/// 由 lulubot-server 转给在线的 LuluBot.app 执行，避免后台进程拿不到 TCC 授权或无法弹窗。
public struct SystemActionRequest: Codable, Equatable, Sendable, Identifiable {
    /// 在 Mac 上用 Rex 打开 Bot 的会话（手机端发起，经 server 转给 App）
    public static let openInRexAction = "open_in_rex"
    /// `openInRexAction` 的参数名：要打开的子 Agent（缺省时打开 Bot 自己）
    public static let subagentArgument = "subagent"
    /// `openInRexAction` 的参数名：要在 Rex 中打开的目标会话 ID（缺省时打开 Bot 主会话）
    public static let openInRexThreadArgument = "thread_id"

    public let id: String
    public let action: String
    public let arguments: [String: String]
    public let botId: String?
    public let botName: String?
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        action: String,
        arguments: [String: String] = [:],
        botId: String? = nil,
        botName: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.action = action
        self.arguments = arguments
        self.botId = botId
        self.botName = botName
        self.createdAt = createdAt
    }
}

public struct SystemActionResponse: Codable, Equatable, Sendable {
    public let id: String
    public let ok: Bool
    public let output: String

    public init(id: String, ok: Bool, output: String) {
        self.id = id
        self.ok = ok
        self.output = output
    }
}
