import Foundation

/// 附加到本次投递的外部文件/图片/链接项
public struct ContextAttachment: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, Sendable {
        case file
        case image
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

/// 从 macOS 系统采集到的精简结构化上下文信封（聚焦三大核心输入：选中文字、框选截图+OCR、剪贴板/拖放附件）
/// 本结构即是待发送状态本身，移除原先冗余易失步的 ContextSelection
public struct ContextEnvelope: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?
    public var selectedText: String?
    public var screenshotTempPath: String?
    public var screenshotOCRText: String?
    public var attachments: [ContextAttachment]

    public init(
        capturedAt: Date = Date(),
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        selectedText: String? = nil,
        screenshotTempPath: String? = nil,
        screenshotOCRText: String? = nil,
        attachments: [ContextAttachment] = []
    ) {
        self.capturedAt = capturedAt
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.selectedText = selectedText
        self.screenshotTempPath = screenshotTempPath
        self.screenshotOCRText = screenshotOCRText
        self.attachments = attachments
    }

    /// 是否包含用户可发送的实质上下文内容
    public var hasPayload: Bool {
        !(selectedText?.isEmpty ?? true)
            || screenshotTempPath != nil
            || !(screenshotOCRText?.isEmpty ?? true)
            || !attachments.isEmpty
    }

    public mutating func clearSelection() {
        selectedText = nil
        appName = nil
        bundleIdentifier = nil
        windowTitle = nil
    }

    public mutating func clearScreenshot() {
        screenshotTempPath = nil
        screenshotOCRText = nil
    }
}
