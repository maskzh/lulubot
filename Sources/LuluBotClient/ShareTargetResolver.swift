import Foundation

/// 分享内容落到草稿的目标会话候选（按侧栏顺序）
public struct ShareTargetCandidate: Equatable, Sendable {
    public let id: String
    public let isGroup: Bool

    public init(id: String, isGroup: Bool) {
        self.id = id
        self.isGroup = isGroup
    }
}

/// 分享没有指定会话时，解析内容该落到哪个会话：优先最近打开的会话，其次侧栏第一个 Bot，最后退回第一个会话
public enum ShareTargetResolver {
    public static func resolve(lastOpenedId: String?, candidates: [ShareTargetCandidate]) -> String? {
        guard !candidates.isEmpty else { return nil }
        if let lastOpenedId, candidates.contains(where: { $0.id == lastOpenedId }) {
            return lastOpenedId
        }
        return (candidates.first(where: { !$0.isGroup }) ?? candidates[0]).id
    }
}

/// 从分享面板顶部点选的 Bot 建议里解析目标会话：优先会话标识，其次第一个收件人
public enum ShareIntentTarget {
    public static func conversationId(conversationIdentifier: String?, recipientIdentifiers: [String]) -> String? {
        let candidates = [conversationIdentifier] + recipientIdentifiers.map(Optional.some)
        return candidates.compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
    }
}

