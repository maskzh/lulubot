import Foundation

/// 跨服务器唯一标识一个会话（Bot 或群聊）
public struct ConversationRef: Codable, Hashable, Sendable {
    /// 所属服务器的规范化标识
    public var serverId: String
    /// 会话在所属服务器内的 ID
    public var conversationId: String

    /// 复合键分隔符
    private static let keySeparator: Character = "|"

    /// 复合 key 编解码（用于字典、缓存的字符串键）
    public init?(rawValue: String) {
        guard let separator = rawValue.firstIndex(of: Self.keySeparator) else { return nil }
        let serverPart = ServerIdentifier.normalize(String(rawValue[..<separator]))
        let conversationPart = String(rawValue[rawValue.index(after: separator)...])
        guard !serverPart.isEmpty, !conversationPart.isEmpty else { return nil }
        self.init(serverId: serverPart, conversationId: conversationPart)
    }

    public init(serverId: String, conversationId: String) {
        self.serverId = ServerIdentifier.normalize(serverId)
        self.conversationId = conversationId
    }

    /// 复合 key（serverId|conversationId）
    public var rawValue: String {
        "\(serverId)\(Self.keySeparator)\(conversationId)"
    }

    /// 复合 key 语义别名
    public var compositeKey: String { rawValue }

    private enum CodingKeys: String, CodingKey {
        case serverId
        case conversationId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let serverId = try container.decode(String.self, forKey: .serverId)
        let conversationId = try container.decode(String.self, forKey: .conversationId)
        self.init(serverId: serverId, conversationId: conversationId)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(serverId, forKey: .serverId)
        try container.encode(conversationId, forKey: .conversationId)
    }
}
