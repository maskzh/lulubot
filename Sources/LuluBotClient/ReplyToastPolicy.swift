import Foundation

/// 应用内新回复提示的内容：一个会话只保留最新一条
public struct ReplyToastItem: Equatable, Sendable {
    /// 提示所属会话（单聊为 Bot id，群聊为群 id），点击时跳转过去
    public let conversationId: String
    /// 展示文案，形如「Bot 名：回复摘要」
    public let message: String

    public init(conversationId: String, message: String) {
        self.conversationId = conversationId
        self.message = message
    }
}

/// 新回复应用内提示的纯判定逻辑：是否弹、摘要截断、连续回复合并（便于单测）
public enum ReplyToastPolicy {
    /// 摘要最多保留的字符数，超出截断并加省略号
    public static let summaryLimit = 60

    /// 是否应弹提示：App 在前台，且当前打开的会话不是该回复所属会话
    public static func shouldPresent(
        conversationId: String,
        visibleConversationId: String?,
        isForeground: Bool
    ) -> Bool {
        isForeground && visibleConversationId != conversationId
    }

    /// 把回复正文压成单行摘要：空白（含换行）折叠成一个空格、去掉首尾，超出 limit 截断并加省略号
    public static func summary(_ text: String, limit: Int = summaryLimit) -> String {
        guard limit > 0 else { return "" }
        let singleLine = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard singleLine.count > limit else { return singleLine }
        return String(singleLine.prefix(limit)) + "…"
    }

    /// 组装提示文案：有摘要时为「Bot 名：摘要」，摘要为空时只显示 Bot 名
    public static func message(botName: String, reply: String, limit: Int = summaryLimit) -> String {
        let summary = summary(reply, limit: limit)
        return summary.isEmpty ? botName : "\(botName)：\(summary)"
    }

    /// 合并连续回复：只保留最新一条（同一会话即该会话最新回复，不同会话也不排队刷屏）
    public static func merge(pending: ReplyToastItem?, incoming: ReplyToastItem) -> ReplyToastItem {
        incoming
    }
}
