import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LuluBotCore

/// 飞书 IM 渠道驱动：封装长连接接收、消息解析、图片/文件附件下载、处理中表情反馈与 Markdown 回复回传
public actor FeishuChannelDriver: IMChannelDriver {
    public nonisolated let kind: IMChannelKind = .feishu

    /// 收到飞书消息时先贴上的「正在处理」表情类型（飞书标准枚举：正在输入）
    private static let processingEmojiType = "Typing"
    /// 单会话最多缓存的未清理表情条数上限，防止任务异常中断时无限增长
    private static let maxPendingReactionsPerChat = 32

    private struct PendingReaction {
        let messageId: String
        let reactionIdTask: Task<String?, Never>
    }

    private let channelId: String
    private let config: FeishuChannelConfig
    private let policy: IMChannelPolicy
    private let api: FeishuAPIClient
    private let wsClient: FeishuWebSocketClient
    private var cachedBotOpenId: String = ""
    /// 按会话记录尚未移除的「正在处理」表情，回复发出时一并清理（同时覆盖连续插话）
    private var pendingReactionsByChat: [String: [PendingReaction]] = [:]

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

    public func start(
        onEvent: @escaping @Sendable (IMDriverEvent) -> Void,
        onCardAction: (@Sendable (IMCardActionEvent) async -> IMCardActionResponse?)? = nil
    ) async {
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
            },
            onCardPayload: { [weak self] payload in
                guard let self else { return nil }
                return await self.handleCardPayload(payload, onCardAction: onCardAction)
            }
        )
    }

    public func stop() async {
        for entries in pendingReactionsByChat.values {
            for entry in entries { entry.reactionIdTask.cancel() }
        }
        pendingReactionsByChat.removeAll()
        await wsClient.stop()
    }

    public func sendReply(_ message: IMOutgoingMessage, to target: IMReplyTarget) async throws {
        defer { finishReply(to: target) }
        try await api.sendMarkdownReply(message.markdown, to: target)
    }

    /// 撤掉用户消息上「处理中」的表情（回复结论并进卡片、不单独发文字时也要调用）
    public func finishReply(to target: IMReplyTarget) {
        let pending = takePendingReactions(forChatId: target.chatId, replyToMessageId: target.replyToMessageId)
        guard !pending.isEmpty else { return }
        let api = self.api
        Task {
            for item in pending {
                if let reactionId = await item.reactionIdTask.value {
                    try? await api.deleteReaction(messageId: item.messageId, reactionId: reactionId)
                }
            }
        }
    }

    public func sendCard(_ surface: BotSurface, to target: IMReplyTarget) async throws -> String {
        let api = self.api
        let imageKeys = await FeishuLocalImageResolver.resolveSurfaceImageKeys(for: surface) { fileURL in
            try await api.uploadImage(fileURL: fileURL)
        }
        let cardJSON = try A2UIFeishuTranslator.translateToJSON(surface, resolvedImageKeys: imageKeys)
        return try await api.sendInteractiveCard(cardJSON: cardJSON, to: target)
    }

    public func updateCard(messageId: String, surface: BotSurface) async throws {
        let api = self.api
        let imageKeys = await FeishuLocalImageResolver.resolveSurfaceImageKeys(for: surface) { fileURL in
            try await api.uploadImage(fileURL: fileURL)
        }
        let cardJSON = try A2UIFeishuTranslator.translateToJSON(surface, resolvedImageKeys: imageKeys)
        try await api.updateInteractiveCard(messageId: messageId, cardJSON: cardJSON)
    }

    private func handleCardPayload(
        _ payload: Data,
        onCardAction: (@Sendable (IMCardActionEvent) async -> IMCardActionResponse?)?
    ) async -> Data? {
        guard let event = FeishuEventParser.parseCardAction(eventData: payload, channelId: channelId),
              let onCardAction,
              let response = await onCardAction(event) else {
            return nil
        }
        return FeishuEventParser.encodeCardActionResponse(response)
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
                    kind: file.kind,
                    localPath: fileURL.path,
                    fileName: file.fileName
                ))
            }
        }

        // 若纯附件消息且全部下载失败且无正文，跳过投递避免空消息
        guard !parsed.text.isEmpty || !attachments.isEmpty else { return }

        // 先异步给原消息贴上「输入中」表情，不阻塞任务入队（缺权限或接口异常时静默忽略）
        addProcessingReaction(chatId: parsed.chatId, messageId: parsed.messageId)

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

    private func addProcessingReaction(chatId: String, messageId: String) {
        let api = self.api
        let task = Task<String?, Never> {
            try? await api.addReaction(messageId: messageId, emojiType: Self.processingEmojiType)
        }
        var list = pendingReactionsByChat[chatId] ?? []
        list.append(PendingReaction(messageId: messageId, reactionIdTask: task))
        if list.count > Self.maxPendingReactionsPerChat {
            list.removeFirst(list.count - Self.maxPendingReactionsPerChat)
        }
        pendingReactionsByChat[chatId] = list
    }

    private func takePendingReactions(forChatId chatId: String, replyToMessageId: String) -> [PendingReaction] {
        var taken = pendingReactionsByChat.removeValue(forKey: chatId) ?? []
        if !replyToMessageId.isEmpty, !taken.contains(where: { $0.messageId == replyToMessageId }) {
            // 兜底：若历史记录按其他 chatId 键入，也一并找出移除
            for (key, list) in pendingReactionsByChat {
                let matched = list.filter { $0.messageId == replyToMessageId }
                if !matched.isEmpty {
                    taken.append(contentsOf: matched)
                    let remaining = list.filter { $0.messageId != replyToMessageId }
                    if remaining.isEmpty {
                        pendingReactionsByChat.removeValue(forKey: key)
                    } else {
                        pendingReactionsByChat[key] = remaining
                    }
                }
            }
        }
        return taken
    }
}
