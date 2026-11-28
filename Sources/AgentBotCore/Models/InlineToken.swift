import Foundation

/// 输入框与已发送消息中统一使用的原子化内联 `@` 标签（上下文、附件、工具、技能、Bot 均同一模型表达）
public struct InlineToken: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case selection
        case screenshot
        case file
        case image
        case url
        case reminders
        case calendar
        case tool
        case skill
        case bot
    }

    public let id: String
    public let kind: Kind
    public let title: String
    public let symbol: String
    /// 悬停或点击预览的详细内容（如选区摘要、文件路径、工具说明）
    public var detail: String?
    /// 点击可直接打开的本地文件路径或 URL
    public var openPathOrURL: String?
    /// 工具 / 技能 / Bot 的规范引用名
    public var referenceName: String?
    /// 关联到 ContextEnvelope 的键（"selection"、"screenshot" 或 attachment.id），删掉标签时同步清理底层载荷
    public var contextKey: String?

    public init(
        id: String = "tok-\(UUID().uuidString.prefix(8).lowercased())",
        kind: Kind,
        title: String,
        symbol: String,
        detail: String? = nil,
        openPathOrURL: String? = nil,
        referenceName: String? = nil,
        contextKey: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.openPathOrURL = openPathOrURL
        self.referenceName = referenceName
        self.contextKey = contextKey
    }

    /// 供打开文件或网页使用的 URL
    public var openURL: URL? {
        guard let raw = openPathOrURL, !raw.isEmpty else { return nil }
        if kind == .url { return URL(string: raw) }
        return URL(fileURLWithPath: raw)
    }

    /// 从 MentionItem 构造工具 / 技能 / Bot 内联标签
    public static func fromMention(_ item: MentionItem) -> InlineToken {
        let kind: Kind = switch item.category {
        case .tool: .tool
        case .skill: .skill
        case .bot: .bot
        case .context: .file
        }
        return InlineToken(
            kind: kind,
            title: item.referenceName ?? item.title,
            symbol: item.symbol,
            detail: item.subtitle,
            referenceName: item.referenceName ?? item.title
        )
    }

    /// 从 ContextAttachment 构造文件 / 图片 / 链接 / 日程 / 提醒内联标签
    public static func fromAttachment(_ item: ContextAttachment, kindOverride: Kind? = nil, symbolOverride: String? = nil, detailOverride: String? = nil) -> InlineToken {
        let kind: Kind = kindOverride ?? {
            switch item.kind {
            case .image: return .image
            case .url: return .url
            case .file: return .file
            }
        }()
        let symbol: String = symbolOverride ?? {
            switch item.kind {
            case .image: return "photo"
            case .url: return "link"
            case .file: return "doc"
            }
        }()
        return InlineToken(
            kind: kind,
            title: item.displayName,
            symbol: symbol,
            detail: detailOverride ?? item.pathOrURL,
            openPathOrURL: item.pathOrURL,
            contextKey: item.id
        )
    }
}

/// 消息内容片段：纯文本与原子化内联标签按原句顺序交替组成
public enum MessageSegment: Codable, Equatable, Hashable, Sendable {
    case text(String)
    case token(InlineToken)

    private enum CodingKeys: String, CodingKey {
        case type, text, token
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case "token":
            self = .token(try c.decode(InlineToken.self, forKey: .token))
        default:
            self = .text(try c.decodeIfPresent(String.self, forKey: .text) ?? "")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let value):
            try c.encode("text", forKey: .type)
            try c.encode(value, forKey: .text)
        case .token(let token):
            try c.encode("token", forKey: .type)
            try c.encode(token, forKey: .token)
        }
    }
}

public extension Array where Element == MessageSegment {
    /// 展开为自然可读的纯文本（标签以 `@标题` 表达，用于复制与发给 Agent）
    var plainText: String {
        map { segment in
            switch segment {
            case .text(let s): return s
            case .token(let t): return "@\(t.title)"
            }
        }.joined()
    }

    /// 提取所有内联标签
    var inlineTokens: [InlineToken] {
        compactMap {
            if case .token(let t) = $0 { return t }
            return nil
        }
    }

    /// 是否包含非空文本或任意标签
    var hasContent: Bool {
        contains { segment in
            switch segment {
            case .token: return true
            case .text(let s): return !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }
}
