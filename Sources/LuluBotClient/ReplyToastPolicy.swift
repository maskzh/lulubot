import Foundation

/// 新回复应用内通知的纯判定逻辑：是否弹、标题、摘要截断、停留时长（便于单测）
public enum ReplyToastPolicy {
    /// 摘要最多保留的字符数，超出截断并加省略号（横幅正文最多两行）
    public static let summaryLimit = 60
    /// 新回复通知的停留时长：比普通通知长，留够读完两行摘要的时间
    public static let duration: Duration = .seconds(6)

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

    /// 通知标题：单聊为 Bot 名，群聊为「群名 · Bot 名」
    public static func title(botName: String, groupName: String?) -> String {
        groupName.map { "\($0) · \(botName)" } ?? botName
    }
}
