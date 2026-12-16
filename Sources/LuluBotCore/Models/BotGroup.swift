import Foundation

/// 群聊：多个 Bot 与用户在同一个对话里，Bot 自行判断是否发言，可互相 @ 接力。
/// 群里的消息都是任务记录（会话 id 即群 id）：用户发言是 `botId == 群 id` 的任务，成员发言是该成员群任务的 reply，
/// 因此对话流、输入框、过程记录、重试与停止全部复用单聊链路
public struct BotGroup: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public var name: String
    /// 成员 Bot id（按加入顺序）
    public var memberIds: [String]
    public let createdAt: Date
    /// 各成员已看过的群消息 id（投递或补充给它的、它自己的发言）；不按位置记游标，同一秒内先后落盘的消息也不会漏投
    public var seenIds: [String: [String]]
    /// 是否置顶：置顶群聊排在会话列表最前
    public var isPinned: Bool

    /// 群成员下限
    public static let minMembers = 2
    /// 群成员上限
    public static let maxMembers = 6
    /// 用户每次发言后，Bot 之间最多连续发言的条数（达到后停止自动投递，等用户再发言，防止 Bot 互相接话停不下来）
    public static let maxBotMessagesPerUserMessage = 12
    /// 投递时最多附带的未读消息条数（更早的省略）
    public static let maxContextMessages = 20

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        memberIds: [String],
        createdAt: Date = Date(),
        seenIds: [String: [String]] = [:],
        isPinned: Bool = false
    ) {
        self.id = id
        self.name = name
        self.memberIds = memberIds
        self.createdAt = createdAt
        self.seenIds = seenIds
        self.isPinned = isPinned
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, memberIds, createdAt, seenIds, isPinned
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        memberIds = try c.decodeIfPresent([String].self, forKey: .memberIds) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        seenIds = try c.decodeIfPresent([String: [String]].self, forKey: .seenIds) ?? [:]
        isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }
}

/// 从群任务记录推导出的一条群消息：用户发言（senderBotId 为空）或某个成员的 reply
public struct GroupMessage: Equatable, Sendable, Identifiable {
    /// 所属任务 id
    public let id: String
    public let senderBotId: String?
    public let text: String
    public let createdAt: Date

    /// 按时间排列群里的消息（用户发言 + 已回复的成员任务）
    public static func messages(from tasks: [DispatchTask], groupId: String) -> [GroupMessage] {
        tasks.compactMap { task -> GroupMessage? in
            guard task.groupId == groupId else { return nil }
            if task.isGroupPost {
                return GroupMessage(id: task.id, senderBotId: nil, text: task.userFacingPrompt, createdAt: task.createdAt)
            }
            guard let reply = task.reply else { return nil }
            return GroupMessage(id: task.id, senderBotId: task.botId, text: reply.text, createdAt: reply.createdAt)
        }
        // 落盘时间只精确到秒：同一秒内按 id 定序，保证每次读取顺序一致（投递进度按位置判断未读）
        .sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }
}

extension DispatchTask {
    /// 用户在群里的发言（任务的 botId 是群 id）
    public var isGroupPost: Bool { groupId != nil && botId == groupId }
    /// 投递给群成员的任务：对话里只显示它的 reply（发言），不显示投递内容
    public var isGroupMemberTask: Bool { groupId != nil && botId != groupId }
}
