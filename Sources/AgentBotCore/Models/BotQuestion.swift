import Foundation

/// Bot 通过 agentbot 的 ask_user 向用户发起的问卷（一次可含多个问题），在 AgentBot 界面作答
public struct BotQuestion: Codable, Equatable, Sendable, Identifiable {
    public struct Option: Codable, Equatable, Sendable {
        public var label: String
        public var description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public struct Item: Codable, Equatable, Sendable {
        public var question: String
        /// 简短标签（如「频道」）
        public var header: String?
        public var options: [Option]
        public var multiSelect: Bool

        public init(question: String, header: String? = nil, options: [Option], multiSelect: Bool = false) {
            self.question = question
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    public let id: String
    public let botId: String
    public var items: [Item]
    public var createdAt: Date
    /// 每个问题的回答（选中的选项或自由输入）；为空表示尚未作答
    public var answers: [[String]]?

    public init(id: String = UUID().uuidString.lowercased(), botId: String, items: [Item], createdAt: Date = Date(), answers: [[String]]? = nil) {
        self.id = id
        self.botId = botId
        self.items = items
        self.createdAt = createdAt
        self.answers = answers
    }
}
