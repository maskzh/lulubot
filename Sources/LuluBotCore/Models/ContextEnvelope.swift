import Foundation

/// 附加到本次投递的外部文件/图片/链接项
public struct ContextAttachment: Codable, Equatable, Sendable, Identifiable {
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
    /// 是否为临时文件（true 时落盘阶段会拷贝进 inbox/attachments/）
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

/// 用户引用的一条历史消息（Bot 回复或用户发言），随 context.json 传递给 Agent
public struct QuotedMessage: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// 被引用原消息的发送方类型
    public enum Source: String, Codable, Hashable, Sendable {
        case reply
        case user
    }

    /// 与 InlineToken.contextKey 对应的唯一标识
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

/// 从 macOS 系统采集到的精简结构化上下文信封（聚焦核心输入：选中文字、框选截图、剪贴板/拖放附件与引用回复）
/// 本结构即是待发送状态本身，移除原先冗余易失步的 ContextSelection
public struct ContextEnvelope: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?
    public var selectedText: String?
    public var screenshotTempPath: String?
    public var attachments: [ContextAttachment]
    /// 用户引用的历史回复列表（支持一条消息同时引用多条回复）
    public var quotedMessages: [QuotedMessage]

    private enum CodingKeys: String, CodingKey {
        case capturedAt, appName, bundleIdentifier, windowTitle
        case selectedText, screenshotTempPath, attachments, quotedMessages
    }

    public init(
        capturedAt: Date = Date(),
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        selectedText: String? = nil,
        screenshotTempPath: String? = nil,
        attachments: [ContextAttachment] = [],
        quotedMessages: [QuotedMessage] = []
    ) {
        self.capturedAt = capturedAt
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.selectedText = selectedText
        self.screenshotTempPath = screenshotTempPath
        self.attachments = attachments
        self.quotedMessages = quotedMessages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        capturedAt = try c.decodeIfPresent(Date.self, forKey: .capturedAt) ?? Date()
        appName = try c.decodeIfPresent(String.self, forKey: .appName)
        bundleIdentifier = try c.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
        selectedText = try c.decodeIfPresent(String.self, forKey: .selectedText)
        screenshotTempPath = try c.decodeIfPresent(String.self, forKey: .screenshotTempPath)
        attachments = try c.decodeIfPresent([ContextAttachment].self, forKey: .attachments) ?? []
        quotedMessages = try c.decodeIfPresent([QuotedMessage].self, forKey: .quotedMessages) ?? []
    }

    /// 是否包含用户可发送的实质上下文内容
    public var hasPayload: Bool {
        !(selectedText?.isEmpty ?? true)
            || screenshotTempPath != nil
            || !attachments.isEmpty
            || !quotedMessages.isEmpty
    }

    public mutating func clearSelection() {
        selectedText = nil
        appName = nil
        bundleIdentifier = nil
        windowTitle = nil
    }

    public mutating func clearScreenshot() {
        screenshotTempPath = nil
    }

    /// 按草稿中仍保留的内联胶囊 contextKey 清理已被删除的上下文载荷，返回是否有变动
    @discardableResult
    public mutating func prune(keeping activeKeys: Set<String>) -> Bool {
        var changed = false
        if selectedText != nil && !activeKeys.contains("selection") {
            clearSelection()
            changed = true
        }
        if screenshotTempPath != nil && !activeKeys.contains("screenshot") {
            clearScreenshot()
            changed = true
        }
        let beforeAttachments = attachments.count
        attachments.removeAll { !activeKeys.contains($0.id) }
        if attachments.count != beforeAttachments { changed = true }
        let beforeQuotes = quotedMessages.count
        quotedMessages.removeAll { !activeKeys.contains($0.id) }
        if quotedMessages.count != beforeQuotes { changed = true }
        return changed
    }
}
