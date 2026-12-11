import Foundation

/// 投递给 Bot 会话的消息统一用 XML 标签包裹：`<lulubot task="…" from="…">正文</lulubot>`，正文保留换行。
/// 怎么回应各类消息只写在 AGENTS.md 托管块（`BotInstructions`），消息本身只带数据
public enum BotMessageEnvelope {
    /// 外层标签名
    public static let tag = "lulubot"
    /// 群聊里每条发言的标签名
    static let messageTag = "message"

    /// 任务消息的类型（新任务不写）
    public enum Kind: String, Sendable {
        /// 对进行中任务的补充
        case followup
        /// 本轮结束却没有 reply 的提醒
        case reminder
        /// 其他 Bot 回传的结论
        case reply
    }

    /// 用外层标签包住正文；值为 nil 的属性不写
    public static func wrap(_ attributes: [(String, String?)], body: String) -> String {
        element(tag, attributes, body: escapeClosingTags(body.trimmingCharacters(in: .whitespacesAndNewlines), tags: [tag]))
    }

    /// 生成一个元素；正文为空时自闭合，正文由调用方负责转义
    public static func element(_ name: String, _ attributes: [(String, String?)], body: String) -> String {
        let attrs = attributes.compactMap { key, value in value.map { " \(key)=\"\(escapeAttribute($0))\"" } }.joined()
        return body.isEmpty ? "<\(name)\(attrs)/>" : "<\(name)\(attrs)>\n\(body)\n</\(name)>"
    }

    /// 属性值转义：& < " 与换行
    static func escapeAttribute(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// 正文原样保留，只把会提前闭合外层的结束标签转义
    static func escapeClosingTags(_ text: String, tags: [String]) -> String {
        tags.reduce(text) { $0.replacingOccurrences(of: "</\($1)", with: "&lt;/\($1)") }
    }

    /// 任务来源属性：from=user / bot（附 bot 名）/ group（附群名）/ card / IM 渠道（附 chat=dm|group）
    public static func origin(of task: DispatchTask, botName: (String) -> String?, groupName: (String) -> String?) -> [(String, String?)] {
        if task.isSystemMessage { return [("from", "card")] }
        if let groupId = task.groupId { return [("from", "group"), ("group", groupName(groupId) ?? groupId)] }
        if let im = task.imSource { return [("from", im.channelKind.rawValue), ("chat", im.chatType == .group ? "group" : "dm")] }
        if let botId = task.fromBotId ?? task.senderBotId { return [("from", "bot"), ("bot", botName(botId) ?? botId)] }
        return [("from", "user")]
    }

    /// 其他 Bot 回传的结论：由它写成、但不是它发起的请求
    static func isForwardedReply(_ task: DispatchTask) -> Bool {
        task.groupId == nil && task.fromBotId == nil && task.senderBotId != nil
    }
}
