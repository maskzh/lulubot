import Foundation
import LuluBotCore
import LuluBotIM

// MARK: - IM 渠道生命周期、入站投递与回复回传

extension AppState {
    /// 启动 IM 渠道管理器并绑定回调（AppState 初始化时调用一次）
    func startIMChannels() {
        let manager = imManager
        let initialBots = bots
        Task { [weak self] in
            await manager.configureHandlers(
                onStateChange: { [weak self] key, state in
                    Task { @MainActor [weak self] in
                        self?.imStatuses[key] = state
                    }
                },
                onIncomingMessage: { [weak self] botId, message in
                    Task { @MainActor [weak self] in
                        self?.handleIncomingIMMessage(message, forBotId: botId)
                    }
                }
            )
            await manager.sync(bots: initialBots)
        }
    }

    /// 同步所有 Bot 的 IM 渠道运行态（Bot 新增、更新或删除后调用）
    func syncIMChannels() {
        let manager = imManager
        let currentBots = bots
        Task {
            await manager.sync(bots: currentBots)
        }
    }

    /// 停止全部 IM 连接（彻底退出应用时调用）
    func stopIMChannels() {
        let manager = imManager
        Task {
            await manager.stopAll()
        }
    }

    /// 查询指定 Bot 某 IM 渠道的实时连接状态
    func imConnectionState(for botId: String, channelId: String) -> IMConnectionState {
        imStatuses[IMChannelKey(botId: botId, channelId: channelId)] ?? .disconnected
    }

    /// 更新指定 Bot 的单个 IM 渠道配置并立即同步连接
    func updateIMChannel(_ config: IMChannelConfig, for bot: Bot) {
        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        if let index = updated.imChannels.firstIndex(where: { $0.id == config.id }) {
            updated.imChannels[index] = config
        } else {
            updated.imChannels.append(config)
        }
        updateBot(updated)
    }

    /// 删除指定 Bot 的单个 IM 渠道配置并断开连接
    func removeIMChannel(id channelId: String, for bot: Bot) {
        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        updated.imChannels.removeAll { $0.id == channelId }
        updateBot(updated)
    }

    /// 测试一条 IM 渠道配置的凭据与连通性
    func testIMConnection(_ config: IMChannelConfig) async throws -> IMTestResult {
        try await imManager.testConnection(config: config)
    }

    /// 处理 IM 入站消息：封装收件箱上下文并投递给目标 Bot（同会话进行中时合并为补充）
    func handleIncomingIMMessage(_ message: IMIncomingMessage, forBotId botId: String) {
        guard let bot = bots.first(where: { $0.id == botId }) else { return }
        let policy = bot.imChannels.first(where: { $0.id == message.channelId })?.policy ?? IMChannelPolicy()

        var envelope = ContextEnvelope()
        var segments: [MessageSegment] = []
        for attachment in message.attachments {
            let fileName = attachment.fileName ?? URL(fileURLWithPath: attachment.localPath).lastPathComponent
            let kind: ContextAttachment.Kind = attachment.kind == .image ? .image : .file
            let item = ContextAttachment(
                kind: kind,
                displayName: fileName,
                pathOrURL: attachment.localPath,
                isTemporary: true
            )
            envelope.attachments.append(item)
            segments.append(.token(InlineToken.fromAttachment(item)))
        }

        let displayPrompt = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !displayPrompt.isEmpty {
            if !segments.isEmpty { segments.append(.text(" ")) }
            segments.append(.text(displayPrompt))
        }

        let channelTag = message.chatType == .group
            ? "[\(message.channelKind.displayName)群聊]"
            : "[\(message.channelKind.displayName)单聊]"
        let basePrompt = displayPrompt.isEmpty ? "请分析附带的图片或内容并给出简明结论。" : displayPrompt
        let effectivePrompt = "\(channelTag) \(basePrompt)"
        let source = message.messageSource(showInDesktopTranscript: policy.showInDesktopTranscript)

        do {
            // 同一个 IM 会话上一轮还在进行中时，合并为该任务的补充
            let running = tasks.first {
                $0.botId == bot.id
                    && $0.status == .running
                    && $0.fromBotId == nil
                    && $0.reply == nil
                    && $0.imSource?.channelId == source.channelId
                    && $0.imSource?.chatId == source.chatId
            }
            if let running {
                let (updated, followUp) = try store.appendFollowUp(
                    toTask: running.id,
                    for: bot,
                    prompt: effectivePrompt,
                    displayPrompt: displayPrompt,
                    segments: segments.isEmpty ? nil : segments,
                    context: envelope
                )
                reloadTasksFromStore()
                deliverFollowUp(followUp, of: updated, to: bot)
            } else {
                let task = try store.writeInboxBundle(
                    for: bot,
                    prompt: effectivePrompt,
                    displayPrompt: displayPrompt,
                    segments: segments.isEmpty ? nil : segments,
                    imSource: source,
                    context: envelope
                )
                deliver(task: task, to: bot)
            }
        } catch {
            statusBanner = L(
                "\(message.channelKind.displayName)消息投递失败：\(error.localizedDescription)",
                "Failed to dispatch \(message.channelKind.displayName) message: \(error.localizedDescription)"
            )
        }
    }

    /// 任务完成后将最终回复回传到触发该任务的 IM 会话
    func forwardReplyToIMIfNeeded(_ task: DispatchTask) {
        guard let source = task.imSource,
              let replyText = task.reply?.text,
              !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let manager = imManager
        Task { [weak self] in
            do {
                try await manager.sendReply(botId: task.botId, source: source, markdown: replyText)
            } catch {
                await MainActor.run {
                    self?.statusBanner = L(
                        "回传\(source.channelKind.displayName)回复失败：\(error.localizedDescription)",
                        "Failed to send \(source.channelKind.displayName) reply: \(error.localizedDescription)"
                    )
                }
            }
        }
    }

    /// 任务失败时向 IM 会话发送简短提示，避免对端无限等待
    func forwardFailureToIMIfNeeded(_ task: DispatchTask, reason: String) {
        guard let source = task.imSource else { return }
        let manager = imManager
        let notice = L("处理失败：\(reason)", "Failed: \(reason)")
        Task {
            try? await manager.sendReply(botId: task.botId, source: source, markdown: notice)
        }
    }
}
