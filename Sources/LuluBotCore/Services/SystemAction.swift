import Foundation

/// Mac 系统能力调用：涉及 macOS TCC 权限（日历 / 提醒事项 / AppleEvents / 剪贴板 / 打开应用）的操作
/// 由 lulubot-server 转给在线的 LuluBot.app 执行，避免后台进程拿不到 TCC 授权或无法弹窗。
public struct SystemActionRequest: Codable, Equatable, Sendable, Identifiable {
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
