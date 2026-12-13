import Foundation

/// 消息附带的一个文件/图片/链接
public struct AttachmentItem: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case file
        case image
        case video
        case audio
        case url
    }

    public let id: String
    public var kind: Kind
    public var displayName: String
    public var pathOrURL: String
    /// 是否为临时文件（true 时发送时会拷贝进 inbox/<id>/attachments/）
    public var isTemporary: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        kind: Kind,
        displayName: String,
        pathOrURL: String,
        isTemporary: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.pathOrURL = pathOrURL
        self.isTemporary = isTemporary
    }
}

/// 用户引用的一条历史消息（Bot 回复或用户发言），随附件内联给 Agent
public struct QuotedMessage: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// 被引用原消息的发送方类型
    public enum Source: String, Codable, Hashable, Sendable {
        case reply
        case user
    }

    /// 与 InlineToken.attachmentKey 对应的唯一标识
    public let id: String
    /// 被引用原消息所属的任务 ID
    public let taskId: String
    /// 原消息属于 Bot 回复还是用户发言
    public let source: Source
    /// 若引用的是单聊追发（followUp）消息，记录其 followUp ID，用于精准跳转与去重
    public let followUpId: String?
    /// 被引用的完整消息正文
    public let text: String

    public init(
        id: String = "quote-\(UUID().uuidString.prefix(8).lowercased())",
        taskId: String,
        source: Source = .reply,
        followUpId: String? = nil,
        text: String
    ) {
        self.id = id
        self.taskId = taskId
        self.source = source
        self.followUpId = followUpId
        self.text = text
    }

    /// 对应的对话流跳转目标
    public var jumpTarget: TranscriptJumpTarget {
        switch source {
        case .reply:
            return .reply(taskId: taskId)
        case .user:
            if let followUpId, !followUpId.isEmpty {
                return .followUp(taskId: taskId, followUpId: followUpId)
            }
            return .userMessage(taskId: taskId)
        }
    }
}

/// 一条消息带的附件：划词选区、截图、文件/图片/链接与引用的历史消息
/// 草稿里是待发送状态，发送后归档进任务记录，投递时内联成 `<attachment>` 等子标签
public struct MessageAttachments: Codable, Equatable, Sendable {
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?
    public var selectedText: String?
    public var screenshotPath: String?
    public var items: [AttachmentItem]
    /// 用户引用的历史回复列表（支持一条消息同时引用多条回复）
    public var quotedMessages: [QuotedMessage]

    public init(
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        selectedText: String? = nil,
        screenshotPath: String? = nil,
        items: [AttachmentItem] = [],
        quotedMessages: [QuotedMessage] = []
    ) {
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.selectedText = selectedText
        self.screenshotPath = screenshotPath
        self.items = items
        self.quotedMessages = quotedMessages
    }

    /// 是否带了任何附件
    public var isEmpty: Bool {
        (selectedText?.isEmpty ?? true)
            && screenshotPath == nil
            && items.isEmpty
            && quotedMessages.isEmpty
    }


    public mutating func clearSelection() {
        selectedText = nil
        appName = nil
        bundleIdentifier = nil
        windowTitle = nil
    }

    public mutating func clearScreenshot() {
        screenshotPath = nil
    }

    /// 按草稿中仍保留的内联胶囊 attachmentKey 清理已被删除的附件，返回是否有变动
    @discardableResult
    public mutating func prune(keeping activeKeys: Set<String>) -> Bool {
        var changed = false
        if selectedText != nil && !activeKeys.contains("selection") {
            clearSelection()
            changed = true
        }
        if screenshotPath != nil && !activeKeys.contains("screenshot") {
            clearScreenshot()
            changed = true
        }
        let beforeItems = items.count
        items.removeAll { !activeKeys.contains($0.id) }
        if items.count != beforeItems { changed = true }
        let beforeQuotes = quotedMessages.count
        quotedMessages.removeAll { !activeKeys.contains($0.id) }
        if quotedMessages.count != beforeQuotes { changed = true }
        return changed
    }
}

extension MessageAttachments {
    /// 划词选区直接展开进消息正文的最大字符数（超出截断，完整原文放进 `<selection>`）
    public static let maxInlineSelectionLength = 2000

    /// 内联给 Agent 的子标签：划词来源、截图与附件（绝对路径）、引用原文；划词原文已展开在正文里，超长时才在这里附全文
    var agentElements: String {
        typealias E = BotMessageEnvelope
        var lines: [String] = []
        if let selectedText, !selectedText.isEmpty {
            let fullText = selectedText.count > Self.maxInlineSelectionLength ? E.escapeClosingTags(selectedText, tags: ["selection"]) : ""
            if appName != nil || windowTitle != nil || !fullText.isEmpty {
                lines.append(E.element("selection", [("app", appName), ("window", windowTitle)], body: fullText))
            }
        }
        if let screenshotPath {
            lines.append(E.element("attachment", [("kind", "image"), ("name", "screenshot.png"), ("path", screenshotPath)], body: ""))
        }
        lines += items.map {
            E.element("attachment", [("kind", $0.kind.rawValue), ("name", $0.displayName), ("path", $0.pathOrURL)], body: "")
        }
        lines += quotedMessages.map {
            E.element("quote", [("from", $0.source.rawValue)], body: E.escapeClosingTags($0.text, tags: ["quote"]))
        }
        return lines.joined(separator: "\n")
    }
}
