import Foundation

/// macOS 系统通知的跨服路由载荷：通知标识与分组按 `ConversationRef.compositeKey` 去重和清理，
/// `userInfo` 只保存服务器标识与会话自身的 id，供点击通知时还原跳转目标。
public struct SystemNotificationRoute: Equatable, Sendable {
    /// 通知 `userInfo` 中保存会话 id 的键
    public static let conversationIdKey = "botId"
    /// 通知 `userInfo` 中保存所属服务器标识的键
    public static let serverIdKey = "serverId"

    /// 目标会话（单聊 Bot 或群聊）
    public let ref: ConversationRef

    public init(ref: ConversationRef) {
        self.ref = ref
    }

    /// 同一会话所有通知共用的标识前缀（清理已投递通知时按此前缀匹配）
    public var identifierPrefix: String {
        "lulubot.\(ref.compositeKey)."
    }

    /// 通知分组标识（同一会话的通知归为一组）
    public var threadIdentifier: String {
        "bot-\(ref.compositeKey)"
    }

    /// 生成通知请求标识
    public func identifier(_ suffix: String) -> String {
        "\(identifierPrefix)\(suffix)"
    }

    /// 写入系统通知 `userInfo` 的跳转载荷
    public var userInfo: [String: String] {
        [Self.conversationIdKey: ref.conversationId, Self.serverIdKey: ref.serverId]
    }

    /// 从系统通知 `userInfo` 还原跳转目标；旧通知缺少 `serverId` 时按本机处理
    public static func target(fromUserInfo userInfo: [AnyHashable: Any]) -> ConversationRef? {
        guard let conversationId = userInfo[conversationIdKey] as? String, !conversationId.isEmpty else {
            return nil
        }
        let serverId = userInfo[serverIdKey] as? String ?? ServerIdentifier.local
        return ConversationRef(serverId: serverId, conversationId: conversationId)
    }
}
