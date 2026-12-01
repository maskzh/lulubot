import Foundation
import LuluBotCore

/// 单个 IM 渠道的连接运行态
public enum IMConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(botDisplayName: String?)
    case failed(String)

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
    }

    public let kind: Kind
    /// 本地临时文件路径（由 BotStore.writeInboxBundle 归档至 Bot 收件箱）
    public let localPath: String
    public let fileName: String?

    public init(kind: Kind, localPath: String, fileName: String? = nil) {
        self.kind = kind
        self.localPath = localPath
        self.fileName = fileName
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
public struct IMTestResult: Equatable, Sendable {
    public let botDisplayName: String?
    public let detail: String

    public init(botDisplayName: String? = nil, detail: String) {
        self.botDisplayName = botDisplayName
        self.detail = detail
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
    func start(onEvent: @escaping @Sendable (IMDriverEvent) -> Void) async
    func stop() async
    func sendReply(_ message: IMOutgoingMessage, to target: IMReplyTarget) async throws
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
