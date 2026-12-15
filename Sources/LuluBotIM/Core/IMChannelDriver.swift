import Foundation
import LuluBotCore

/// 单个 IM 渠道的连接运行态
public enum IMConnectionState: Codable, Equatable, Sendable {
    case disconnected
    case connecting
    case connected(botDisplayName: String?)
    case failed(String)

    private enum CodingKeys: String, CodingKey {
        case state
        case botDisplayName
        case message
    }

    /// 连接态标识：未连接
    private static let disconnectedState = "disconnected"
    /// 连接态标识：连接中
    private static let connectingState = "connecting"
    /// 连接态标识：已连接
    private static let connectedState = "connected"
    /// 连接态标识：连接失败
    private static let failedState = "failed"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case Self.disconnectedState:
            self = .disconnected
        case Self.connectingState:
            self = .connecting
        case Self.connectedState:
            self = .connected(botDisplayName: try c.decodeIfPresent(String.self, forKey: .botDisplayName))
        case Self.failedState:
            self = .failed(try c.decodeIfPresent(String.self, forKey: .message) ?? "")
        default:
            self = .disconnected
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .disconnected:
            try c.encode(Self.disconnectedState, forKey: .state)
        case .connecting:
            try c.encode(Self.connectingState, forKey: .state)
        case .connected(let botDisplayName):
            try c.encode(Self.connectedState, forKey: .state)
            try c.encodeIfPresent(botDisplayName, forKey: .botDisplayName)
        case .failed(let message):
            try c.encode(Self.failedState, forKey: .state)
            try c.encode(message, forKey: .message)
        }
    }

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var localizedTitle: String {
        switch self {
        case .disconnected: return L("未连接", "Disconnected")
        case .connecting: return L("连接中…", "Connecting…")
        case .connected: return L("已连接", "Connected")
        case .failed: return L("连接失败", "Connection Failed")
        }
    }

    public var errorMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// 从 IM 渠道下载到本地临时目录的媒体附件
public struct IMIncomingAttachment: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case image
        case file
        case video
        case audio
    }

    public let kind: Kind
    /// 本地临时文件路径（由 BotStore.writeTask 归档至 Bot 的 inbox）
    public let localPath: String
    public let fileName: String?

    public init(kind: Kind, localPath: String, fileName: String? = nil) {
        self.kind = kind
        self.localPath = localPath
        self.fileName = fileName
    }
}

/// IM 入站消息转换后的投递载荷（用于写入任务、构造气泡内联胶囊与投递给 Agent）
public struct IMInboxPayload: Equatable, Sendable {
    public let attachments: MessageAttachments
    public let segments: [MessageSegment]?
    public let displayPrompt: String
    public let effectivePrompt: String

    public init(
        attachments: MessageAttachments,
        segments: [MessageSegment]?,
        displayPrompt: String,
        effectivePrompt: String
    ) {
        self.attachments = attachments
        self.segments = segments
        self.displayPrompt = displayPrompt
        self.effectivePrompt = effectivePrompt
    }
}

/// 归一化后的 IM 入站消息（屏蔽各平台事件结构差异）
public struct IMIncomingMessage: Equatable, Sendable {
    public let channelId: String
    public let channelKind: IMChannelKind
    public let messageId: String
    public let chatId: String
    public let chatType: IMChatType
    public let senderId: String
    public let senderName: String?
    /// 去除 @Bot 占位符后的纯文本内容
    public let text: String
    public let attachments: [IMIncomingAttachment]
    public let receivedAt: Date

    public init(
        channelId: String,
        channelKind: IMChannelKind,
        messageId: String,
        chatId: String,
        chatType: IMChatType,
        senderId: String,
        senderName: String? = nil,
        text: String,
        attachments: [IMIncomingAttachment] = [],
        receivedAt: Date = Date()
    ) {
        self.channelId = channelId
        self.channelKind = channelKind
        self.messageId = messageId
        self.chatId = chatId
        self.chatType = chatType
        self.senderId = senderId
        self.senderName = senderName
        self.text = text
        self.attachments = attachments
        self.receivedAt = receivedAt
    }

    /// 纯附件无正文时提供给 Agent 的默认引导提示词
    private static let attachmentOnlyFallbackPrompt = "请分析附带的图片或内容并给出简明结论。"

    /// 转换为持久化在 DispatchTask 上的来源标记
    public func messageSource(showInDesktopTranscript: Bool = true) -> IMMessageSource {
        IMMessageSource(
            channelId: channelId,
            channelKind: channelKind,
            chatId: chatId,
            messageId: messageId,
            chatType: chatType,
            senderName: senderName,
            showInDesktopTranscript: showInDesktopTranscript
        )
    }

    /// 组装消息附件、气泡内联附件胶囊与投递提示词（同时供新任务与进行中补充复用）
    public func buildInboxPayload() -> IMInboxPayload {
        var messageAttachments = MessageAttachments()
        var segments: [MessageSegment] = []

        for attachment in attachments {
            let trimmedName = attachment.fileName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fileName = trimmedName.isEmpty
                ? URL(fileURLWithPath: attachment.localPath).lastPathComponent
                : trimmedName
            let resolvedKind = Self.resolveAttachmentKind(attachment, fileName: fileName)
            let item = AttachmentItem(
                kind: resolvedKind,
                displayName: fileName,
                pathOrURL: attachment.localPath,
                isTemporary: true
            )
            messageAttachments.items.append(item)
            if !segments.isEmpty {
                segments.append(.text(" "))
            }
            segments.append(.token(InlineToken.fromAttachment(item)))
        }

        let displayPrompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !displayPrompt.isEmpty {
            if !segments.isEmpty {
                segments.append(.text(" \(displayPrompt)"))
            } else {
                segments.append(.text(displayPrompt))
            }
        }

        // 渠道与单聊/群聊写在消息头的 from 里，正文只放消息本身
        let effectivePrompt = displayPrompt.isEmpty ? Self.attachmentOnlyFallbackPrompt : displayPrompt

        return IMInboxPayload(
            attachments: messageAttachments,
            segments: segments.isEmpty ? nil : segments,
            displayPrompt: displayPrompt,
            effectivePrompt: effectivePrompt
        )
    }

    /// 结合平台声明类型与文件扩展名归一化附件类别，确保图片/视频/音频/普通文件映射到对应胶囊样式
    private static func resolveAttachmentKind(
        _ attachment: IMIncomingAttachment,
        fileName: String
    ) -> AttachmentItem.Kind {
        switch attachment.kind {
        case .image:
            return .image
        case .video:
            return .video
        case .audio:
            return .audio
        case .file:
            let byName = MediaFileClassifier.kind(forPath: fileName)
            if byName != .file { return byName }
            return MediaFileClassifier.kind(forPath: attachment.localPath)
        }
    }
}

/// 出站回复目标（回传给对应会话或引用原消息回复）
public struct IMReplyTarget: Equatable, Sendable {
    public let chatId: String
    public let replyToMessageId: String
    public let chatType: IMChatType

    public init(chatId: String, replyToMessageId: String, chatType: IMChatType) {
        self.chatId = chatId
        self.replyToMessageId = replyToMessageId
        self.chatType = chatType
    }

    public init(source: IMMessageSource) {
        self.chatId = source.chatId
        self.replyToMessageId = source.messageId
        self.chatType = source.chatType
    }
}

/// 归一化后的 IM 出站消息
public struct IMOutgoingMessage: Equatable, Sendable {
    public let markdown: String

    public init(markdown: String) {
        self.markdown = markdown
    }
}

/// 凭据连通性测试结果
public struct IMTestResult: Codable, Equatable, Sendable {
    public let botDisplayName: String?
    public let detail: String

    public init(botDisplayName: String? = nil, detail: String) {
        self.botDisplayName = botDisplayName
        self.detail = detail
    }
}

/// 归一化后的 IM 交互卡片回调事件（如飞书 card.action.trigger）
public struct IMCardActionEvent: Equatable, Sendable {
    public let channelId: String
    public let channelKind: IMChannelKind
    public let surfaceId: String
    public let botId: String
    public let actionName: String
    public let mode: BotSurface.Mode?
    public let context: [String: A2UIValue]?
    /// 用户提交的表单数据（已还原为标准 A2UI 数据字典）
    public let formData: [String: A2UIValue]?
    public let messageId: String
    public let chatId: String
    public let operatorOpenId: String

    public init(
        channelId: String,
        channelKind: IMChannelKind,
        surfaceId: String,
        botId: String,
        actionName: String,
        mode: BotSurface.Mode? = nil,
        context: [String: A2UIValue]? = nil,
        formData: [String: A2UIValue]? = nil,
        messageId: String,
        chatId: String,
        operatorOpenId: String
    ) {
        self.channelId = channelId
        self.channelKind = channelKind
        self.surfaceId = surfaceId
        self.botId = botId
        self.actionName = actionName
        self.mode = mode
        self.context = context
        self.formData = formData
        self.messageId = messageId
        self.chatId = chatId
        self.operatorOpenId = operatorOpenId
    }
}

/// IM 卡片回调的即时响应（用于在飞书 3 秒 ACK 内返回 toast 与可选原地更新卡片）
public struct IMCardActionResponse: Equatable, Sendable {
    public let toastType: String
    public let toastContent: String
    /// 需要随 ACK 原地刷新的最新卡片快照（可选）
    public let updatedSurface: BotSurface?

    public init(
        toastType: String = "info",
        toastContent: String,
        updatedSurface: BotSurface? = nil
    ) {
        self.toastType = toastType
        self.toastContent = toastContent
        self.updatedSurface = updatedSurface
    }
}

/// 驱动向管理器上报的事件
public enum IMDriverEvent: Sendable {
    case stateChanged(IMConnectionState)
    case messageReceived(IMIncomingMessage)
}

/// 单个 IM 平台接入驱动协议（每个 Bot 的每个已启用渠道对应一个驱动实例）
public protocol IMChannelDriver: Sendable {
    var kind: IMChannelKind { get }
    func start(
        onEvent: @escaping @Sendable (IMDriverEvent) -> Void,
        onCardAction: (@Sendable (IMCardActionEvent) async -> IMCardActionResponse?)?
    ) async
    func stop() async
    func sendReply(_ message: IMOutgoingMessage, to target: IMReplyTarget) async throws
    func sendCard(_ surface: BotSurface, to target: IMReplyTarget) async throws -> String
    func updateCard(messageId: String, surface: BotSurface) async throws
    /// 回复结束但不单独发文字时（结论并进卡片），收尾「处理中」提示
    func finishReply(to target: IMReplyTarget) async
}

public extension IMChannelDriver {
    func finishReply(to target: IMReplyTarget) async {}

    func sendCard(_ surface: BotSurface, to target: IMReplyTarget) async throws -> String {
        throw IMChannelError.unsupportedChannel(kind)
    }

    func updateCard(messageId: String, surface: BotSurface) async throws {
        throw IMChannelError.unsupportedChannel(kind)
    }
}

/// IM 模块通用错误
public enum IMChannelError: LocalizedError, Equatable, Sendable {
    case invalidConfiguration(String)
    case unsupportedChannel(IMChannelKind)
    case driverNotConnected(botId: String, channelId: String)
    case apiError(code: Int, message: String)
    case networkError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidConfiguration(let detail):
            return L("IM 配置无效：\(detail)", "Invalid IM configuration: \(detail)")
        case .unsupportedChannel(let kind):
            return L("暂不支持的 IM 渠道：\(kind.rawValue)", "Unsupported IM channel: \(kind.rawValue)")
        case .driverNotConnected:
            return L("IM 渠道未连接", "IM channel is not connected")
        case .apiError(let code, let message):
            return L("接口报错（\(code)）：\(message)", "API error (\(code)): \(message)")
        case .networkError(let detail):
            return L("网络错误：\(detail)", "Network error: \(detail)")
        }
    }
}
