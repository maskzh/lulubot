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

/// 从 macOS 系统界面采集到的结构化上下文信封
public struct ContextEnvelope: Codable, Equatable, Sendable {
    public var capturedAt: Date
    public var appName: String?
    public var bundleIdentifier: String?
    public var windowTitle: String?
    public var selectedText: String?
    public var browserURL: String?
    public var selectedFilePaths: [String]
    /// 裁剪压缩后的前台窗口 AX 语义树文本
    public var axTreeMarkdown: String?
    /// 落盘后的窗口/框选截图临时路径（投递时会拷贝进任务 inbox 目录）
    public var screenshotTempPath: String?
    /// 对截图做 Apple Vision 本地离线 OCR 提取出的文本
    public var screenshotOCRText: String?
    /// 用户主动粘贴或拖入的附加文件/图片/链接
    public var attachments: [ContextAttachment]

    public init(
        capturedAt: Date = Date(),
        appName: String? = nil,
        bundleIdentifier: String? = nil,
        windowTitle: String? = nil,
        selectedText: String? = nil,
        browserURL: String? = nil,
        selectedFilePaths: [String] = [],
        axTreeMarkdown: String? = nil,
        screenshotTempPath: String? = nil,
        screenshotOCRText: String? = nil,
        attachments: [ContextAttachment] = []
    ) {
        self.capturedAt = capturedAt
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.selectedText = selectedText
        self.browserURL = browserURL
        self.selectedFilePaths = selectedFilePaths
        self.axTreeMarkdown = axTreeMarkdown
        self.screenshotTempPath = screenshotTempPath
        self.screenshotOCRText = screenshotOCRText
        self.attachments = attachments
    }

    public var isEmpty: Bool {
        appName == nil
            && windowTitle == nil
            && (selectedText?.isEmpty ?? true)
            && browserURL == nil
            && selectedFilePaths.isEmpty
            && (axTreeMarkdown?.isEmpty ?? true)
            && screenshotTempPath == nil
            && (screenshotOCRText?.isEmpty ?? true)
            && attachments.isEmpty
    }
}

/// 用户在浮窗中勾选要随本次请求一起发送的上下文项
public struct ContextSelection: Equatable, Sendable {
    public var includeAppMetadata: Bool = true
    public var includeSelectedText: Bool = true
    public var includeBrowserURL: Bool = true
    public var includeSelectedFiles: Bool = true
    public var includeAXTree: Bool = false
    public var includeScreenshot: Bool = false
    public var includeAttachments: Bool = true

    public init(
        includeAppMetadata: Bool = true,
        includeSelectedText: Bool = true,
        includeBrowserURL: Bool = true,
        includeSelectedFiles: Bool = true,
        includeAXTree: Bool = false,
        includeScreenshot: Bool = false,
        includeAttachments: Bool = true
    ) {
        self.includeAppMetadata = includeAppMetadata
        self.includeSelectedText = includeSelectedText
        self.includeBrowserURL = includeBrowserURL
        self.includeSelectedFiles = includeSelectedFiles
        self.includeAXTree = includeAXTree
        self.includeScreenshot = includeScreenshot
        self.includeAttachments = includeAttachments
    }

    /// 按勾选状态过滤原始上下文信封
    public func filtered(_ envelope: ContextEnvelope) -> ContextEnvelope {
        ContextEnvelope(
            capturedAt: envelope.capturedAt,
            appName: includeAppMetadata ? envelope.appName : nil,
            bundleIdentifier: includeAppMetadata ? envelope.bundleIdentifier : nil,
            windowTitle: includeAppMetadata ? envelope.windowTitle : nil,
            selectedText: includeSelectedText ? envelope.selectedText : nil,
            browserURL: includeBrowserURL ? envelope.browserURL : nil,
            selectedFilePaths: includeSelectedFiles ? envelope.selectedFilePaths : [],
            axTreeMarkdown: includeAXTree ? envelope.axTreeMarkdown : nil,
            screenshotTempPath: includeScreenshot ? envelope.screenshotTempPath : nil,
            screenshotOCRText: includeScreenshot ? envelope.screenshotOCRText : nil,
            attachments: includeAttachments ? envelope.attachments : []
        )
    }
}
