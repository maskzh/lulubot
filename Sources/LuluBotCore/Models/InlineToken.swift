import Foundation

/// 输入框与已发送消息中统一使用的原子化内联 `@` 标签（上下文、附件、工具、技能、Bot 均同一模型表达）
public struct InlineToken: Codable, Equatable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case selection
        case screenshot
        case file
        case image
        case video
        case audio
        case url
        case reminders
        case calendar
        case notes
        case shortcuts
        case memory
        case tool
        case skill
        case bot
        case quote
    }

    /// 引用胶囊标题的最大字符数，防止单条胶囊撑宽输入框或气泡
    public static let quoteTitleMaxLength = 18
    /// 引用胶囊悬停预览文本的最大字符数
    public static let quoteDetailMaxLength = 1200
    /// 引用胶囊与引用操作按钮共用的描边风格 SF Symbol 图标名
    public static let quoteSymbol = "text.quote"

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
    /// 关联到 MessageAttachments 的键（"selection"、"screenshot" 或 attachment.id），删掉标签时同步清理底层载荷
    public var attachmentKey: String?
    /// 被引用原消息所属的任务 ID（仅 `.quote` 标签使用，点击胶囊可跳转定位到原消息）
    public var sourceTaskId: String?
    /// 被引用原消息的来源类型（Bot 回复或用户发言，仅 `.quote` 标签使用）
    public var sourceKind: QuotedMessage.Source?
    /// 被引用原消息为追发插话时的 followUp ID（仅 `.quote` 标签使用）
    public var sourceFollowUpId: String?

    public init(
        id: String = "tok-\(UUID().uuidString.prefix(8).lowercased())",
        kind: Kind,
        title: String,
        symbol: String,
        detail: String? = nil,
        openPathOrURL: String? = nil,
        referenceName: String? = nil,
        attachmentKey: String? = nil,
        sourceTaskId: String? = nil,
        sourceKind: QuotedMessage.Source? = nil,
        sourceFollowUpId: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.openPathOrURL = openPathOrURL
        self.referenceName = referenceName
        self.attachmentKey = attachmentKey
        self.sourceTaskId = sourceTaskId
        self.sourceKind = sourceKind
        self.sourceFollowUpId = sourceFollowUpId
    }

    /// 供打开文件或网页使用的 URL
    public var openURL: URL? {
        guard let raw = openPathOrURL, !raw.isEmpty else { return nil }
        if kind == .url { return URL(string: raw) }
        return URL(fileURLWithPath: raw)
    }

    /// 文本型内联标签（选中文字、引用消息）携带的可预览原文（Mac 与 iOS 共用判断）
    public var previewableDetailText: String? {
        guard kind == .selection || kind == .quote,
              let text = detail?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    /// `.quote` 胶囊对应的对话流跳转目标（支持跳转到 Bot 回复、用户主消息或追发消息）
    public var quoteJumpTarget: TranscriptJumpTarget? {
        guard kind == .quote, let taskId = sourceTaskId, !taskId.isEmpty else { return nil }
        switch sourceKind ?? .reply {
        case .reply:
            return .reply(taskId: taskId)
        case .user:
            if let followUpId = sourceFollowUpId, !followUpId.isEmpty {
                return .followUp(taskId: taskId, followUpId: followUpId)
            }
            return .userMessage(taskId: taskId)
        }
    }

    /// 从 MentionItem 构造能力 / 技能 / Bot 内联标签
    public static func fromMention(_ item: MentionItem) -> InlineToken {
        let kind: Kind = {
            switch item.category {
            case .skill: return .skill
            case .bot: return .bot
            case .tool:
                switch item.referenceName {
                case "reminders": return .reminders
                case "calendar": return .calendar
                case "notes": return .notes
                case "shortcuts": return .shortcuts
                case "memory": return .memory
                default: return .tool
                }
            }
        }()
        return InlineToken(
            kind: kind,
            title: item.title,
            symbol: item.symbol,
            detail: item.subtitle,
            referenceName: item.referenceName
        )
    }

    /// 是否为可渲染多模态预览卡片的本地媒体/文件标签（截图、图片、视频、音频、文件）
    public var isMediaAttachment: Bool {
        switch kind {
        case .screenshot, .image, .video, .audio, .file:
            return openPathOrURL != nil
        default:
            return false
        }
    }

    /// 转换为统一的多模态媒体预览项
    public var mediaReference: MediaReference? {
        guard isMediaAttachment, let url = openURL, url.isFileURL else { return nil }
        let mediaKind: AttachmentItem.Kind = switch kind {
        case .screenshot, .image: .image
        case .video: .video
        case .audio: .audio
        case .file: MediaFileClassifier.kind(forPath: url.path)
        default: .file
        }
        return MediaReference(id: id, kind: mediaKind, title: title, url: url)
    }

    /// 从 AttachmentItem 构造文件 / 图片 / 视频 / 音频 / 链接内联标签
    public static func fromAttachment(_ item: AttachmentItem, kindOverride: Kind? = nil, symbolOverride: String? = nil, detailOverride: String? = nil) -> InlineToken {
        let kind: Kind = kindOverride ?? {
            switch item.kind {
            case .image: return .image
            case .video: return .video
            case .audio: return .audio
            case .url: return .url
            case .file: return .file
            }
        }()
        let symbol: String = symbolOverride ?? MediaFileClassifier.symbol(for: item.kind, path: item.pathOrURL)
        return InlineToken(
            kind: kind,
            title: item.displayName,
            symbol: symbol,
            detail: detailOverride ?? item.pathOrURL,
            openPathOrURL: item.pathOrURL,
            attachmentKey: item.id
        )
    }

    /// 从引用消息构造内联胶囊标签：标题单行截断，悬停详情保留较完整预览
    public static func fromQuote(_ quote: QuotedMessage) -> InlineToken {
        let trimmed = quote.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return InlineToken(
            kind: .quote,
            title: quoteTitle(from: trimmed),
            symbol: Self.quoteSymbol,
            detail: trimmed.isEmpty ? nil : String(trimmed.prefix(Self.quoteDetailMaxLength)),
            attachmentKey: quote.id,
            sourceTaskId: quote.taskId,
            sourceKind: quote.source,
            sourceFollowUpId: quote.followUpId
        )
    }

    /// 将多行引用正文折叠为简洁单行摘要，超长时按字符数截断并附加省略号
    public static func quoteTitle(from text: String) -> String {
        let singleLine = text
            .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
        guard !singleLine.isEmpty else { return "引用" }
        guard singleLine.count > Self.quoteTitleMaxLength else { return singleLine }
        return String(singleLine.prefix(Self.quoteTitleMaxLength)) + "…"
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
        joinedText { segment in
            switch segment {
            case .text(let s): return s
            case .token(let t): return "@\(t.title)"
            }
        }
    }

    /// 逐段转成文本后拼接：标签与紧贴的非空白字符之间补一个空格，避免「@研究员的」这类粘连。
    /// 草稿里标签与文字之间不存空格（间距由胶囊外留白提供），只在转成文本时按需分隔
    func joinedText(_ render: (MessageSegment) -> String) -> String {
        var result = ""
        var lastWasToken = false
        for segment in self {
            let piece = render(segment)
            guard let first = piece.first else { continue }
            let isToken: Bool
            if case .token = segment { isToken = true } else { isToken = false }
            if (isToken || lastWasToken), let last = result.last, !last.isWhitespace, !first.isWhitespace {
                result.append(" ")
            }
            result += piece
            lastWasToken = isToken
        }
        return result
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
