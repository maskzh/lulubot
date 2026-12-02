import Foundation
import LuluBotCore

/// 飞书 IM 渠道驱动：封装长连接接收、消息解析、图片附件下载与 Markdown 回复回传
public actor FeishuChannelDriver: IMChannelDriver {
    public nonisolated let kind: IMChannelKind = .feishu

    private let channelId: String
    private let config: FeishuChannelConfig
    private let policy: IMChannelPolicy
    private let api: FeishuAPIClient
    private let wsClient: FeishuWebSocketClient
    private var cachedBotOpenId: String = ""

    public init(
        channelId: String,
        config: FeishuChannelConfig,
        policy: IMChannelPolicy = IMChannelPolicy(),
        session: URLSession = .shared
    ) {
        self.channelId = channelId
        self.config = config
        self.policy = policy
        let api = FeishuAPIClient(config: config, session: session)
        self.api = api
        self.wsClient = FeishuWebSocketClient(api: api, session: session)
    }

    public func start(onEvent: @escaping @Sendable (IMDriverEvent) -> Void) async {
        // 启动前预取一次机器人 open_id，供群聊 @Bot 精准匹配
        if let info = try? await api.fetchBotInfo(), !info.openId.isEmpty {
            cachedBotOpenId = info.openId
        }

        await wsClient.start(
            onStateChange: { state in
                onEvent(.stateChanged(state))
            },
            onEventPayload: { [weak self] payload in
                guard let self else { return }
                Task { await self.handleEventPayload(payload, onEvent: onEvent) }
            }
        )
    }

    public func stop() async {
        await wsClient.stop()
    }

    public func sendReply(_ message: IMOutgoingMessage, to target: IMReplyTarget) async throws {
        try await api.sendMarkdownReply(message.markdown, to: target)
    }

    private func handleEventPayload(
        _ payload: Data,
        onEvent: @escaping @Sendable (IMDriverEvent) -> Void
    ) async {
        if cachedBotOpenId.isEmpty, let info = try? await api.fetchBotInfo(), !info.openId.isEmpty {
            cachedBotOpenId = info.openId
        }

        guard let parsed = FeishuEventParser.parse(
            eventData: payload,
            botOpenId: cachedBotOpenId,
            policy: policy
        ) else {
            return
        }

        var attachments: [IMIncomingAttachment] = []
        if policy.receiveImages {
            for imageKey in parsed.imageKeys {
                if let fileURL = try? await api.downloadImage(messageId: parsed.messageId, imageKey: imageKey) {
                    attachments.append(IMIncomingAttachment(
                        kind: .image,
                        localPath: fileURL.path,
                        fileName: fileURL.lastPathComponent
                    ))
                }
            }
        }
        for file in parsed.files {
            if let fileURL = try? await api.downloadFile(
                messageId: parsed.messageId,
                fileKey: file.fileKey,
                fileName: file.fileName
            ) {
                attachments.append(IMIncomingAttachment(
                    kind: .file,
                    localPath: fileURL.path,
                    fileName: file.fileName
                ))
            }
        }

        // 若纯附件消息且全部下载失败且无正文，跳过投递避免空消息
        guard !parsed.text.isEmpty || !attachments.isEmpty else { return }

        let incoming = IMIncomingMessage(
            channelId: channelId,
            channelKind: .feishu,
            messageId: parsed.messageId,
            chatId: parsed.chatId,
            chatType: parsed.chatType,
            senderId: parsed.senderId,
            text: parsed.text,
            attachments: attachments
        )
        onEvent(.messageReceived(incoming))
    }
}
