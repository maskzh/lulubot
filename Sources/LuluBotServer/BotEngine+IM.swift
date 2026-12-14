import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotIM

// MARK: - IM 渠道生命周期、入站投递与回复回传

extension BotEngine {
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
                },
                onCardAction: { [weak self] botId, event in
                    await MainActor.run { [weak self] in
                        self?.handleIncomingIMCardAction(event, forBotId: botId)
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

    /// 更新指定 Bot 的单个 IM 渠道配置并立即同步连接
    public func updateIMChannel(_ config: IMChannelConfig, for bot: Bot) {
        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        if let index = updated.imChannels.firstIndex(where: { $0.id == config.id }) {
            updated.imChannels[index] = config
        } else {
            updated.imChannels.append(config)
        }
        updateBot(updated)
    }

    /// 删除指定 Bot 的单个 IM 渠道配置并断开连接
    public func removeIMChannel(id channelId: String, for bot: Bot) {
        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        updated.imChannels.removeAll { $0.id == channelId }
        updateBot(updated)
    }

    /// 测试一条 IM 渠道配置的凭据与连通性
    public func testIMConnection(_ config: IMChannelConfig) async throws -> IMTestResult {
        try await imManager.testConnection(config: config)
    }

    /// 处理 IM 入站消息：封装附件并投递给目标 Bot（同会话进行中时合并为补充）
    func handleIncomingIMMessage(_ message: IMIncomingMessage, forBotId botId: String) {
        guard let bot = bots.first(where: { $0.id == botId }) else { return }
        let policy = bot.imChannels.first(where: { $0.id == message.channelId })?.policy ?? IMChannelPolicy()
        let payload = message.buildInboxPayload()
        let source = message.messageSource(showInDesktopTranscript: policy.showInDesktopTranscript)

        do {
            reloadTasksFromStore()
            completeRepliedTasks()
            // 同一个 IM 会话上一轮还在进行中时，合并为该任务的补充
            let running = tasks.first {
                $0.botId == bot.id
                    && $0.status == .running
                    && $0.fromBotId == nil
                    && ($0.reply == nil || !$0.followUps.isEmpty)
                    && $0.imSource?.channelId == source.channelId
                    && $0.imSource?.chatId == source.chatId
            }
            if let running,
               let (updated, followUp) = try store.appendFollowUp(
                   toTask: running.id,
                   for: bot,
                   prompt: payload.effectivePrompt,
                   displayPrompt: payload.displayPrompt,
                   segments: payload.segments,
                   attachments: payload.attachments
               ) {
                reloadTasksFromStore()
                deliverFollowUp(followUp, of: updated, to: bot)
            } else {
                let task = try store.writeTask(
                    for: bot,
                    prompt: payload.effectivePrompt,
                    displayPrompt: payload.displayPrompt,
                    segments: payload.segments,
                    imSource: source,
                    attachments: payload.attachments
                )
                deliver(task: task, to: bot)
            }
        } catch {
            toast(L(
                "\(message.channelKind.displayName)消息投递失败：\(error.localizedDescription)",
                "Failed to dispatch \(message.channelKind.displayName) message: \(error.localizedDescription)"
            ))
        }
    }

    /// 任务完成后将最终回复回传到触发该任务的 IM 会话
    func forwardReplyToIMIfNeeded(_ task: DispatchTask) {
        guard let source = task.imSource,
              let replyText = task.reply?.text,
              !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // 回复引用了已发到该会话的卡片：结论并进卡片原地更新，飞书里只留一条消息
        if let card = BotSurface.imReplyCard(for: task, in: store.loadSurfaces()),
           let merged = try? store.updateSurface(id: card.id, touch: false, { $0.imReplyText = replyText }) {
            // 已发出的卡片直接 PATCH；还没发出的由卡片同步带着结论一起发
            if let messageId = merged.imMessageId, !messageId.isEmpty, let cardSource = merged.imSource {
                patchSurfaceToIM(merged, source: cardSource, messageId: messageId)
            }
            reloadSurfacesFromStore()
            let manager = imManager
            Task { await manager.finishReply(botId: task.botId, source: source) }
            return
        }
        let manager = imManager
        Task { [weak self] in
            do {
                try await manager.sendReply(botId: task.botId, source: source, markdown: replyText)
            } catch {
                await MainActor.run {
                    self?.toast(L(
                        "回传\(source.channelKind.displayName)回复失败：\(error.localizedDescription)",
                        "Failed to send \(source.channelKind.displayName) reply: \(error.localizedDescription)"
                    ))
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

    // MARK: - A2UI 交互卡片出站同步与飞书回调双端联动

    /// 监听 surfaces 变更，自动向 IM 渠道发送新卡片或原地 PATCH 更新已有卡片
    func syncSurfacesToIM(_ currentSurfaces: [BotSurface], isInitialLoad: Bool) {
        for surface in currentSurfaces {
            guard let source = surface.imSource else { continue }

            if let messageId = surface.imMessageId, !messageId.isEmpty {
                if isInitialLoad {
                    // 首次加载时记录历史卡片的 updatedAt，避免启动即全量 PATCH
                    syncedIMSurfaceUpdatedAt[surface.id] = surface.updatedAt
                    continue
                }
                if let lastSynced = syncedIMSurfaceUpdatedAt[surface.id], surface.updatedAt <= lastSynced {
                    continue
                }
                syncedIMSurfaceUpdatedAt[surface.id] = surface.updatedAt
                patchSurfaceToIM(surface, source: source, messageId: messageId)
            } else if surface.status == .active {
                guard !sendingIMSurfaceIds.contains(surface.id) else { continue }
                sendingIMSurfaceIds.insert(surface.id)
                sendNewSurfaceToIM(surface, source: source)
            }
        }
    }

    private func sendNewSurfaceToIM(_ surface: BotSurface, source: IMMessageSource) {
        let manager = imManager
        let snapshotUpdatedAt = surface.updatedAt
        Task { [weak self] in
            do {
                let messageId = try await manager.sendCard(botId: surface.botId, source: source, surface: surface)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.sendingIMSurfaceIds.remove(surface.id)
                    if let updated = try? self.store.updateSurface(id: surface.id, { current in
                        current.imMessageId = messageId
                    }) {
                        self.syncedIMSurfaceUpdatedAt[surface.id] = updated.updatedAt
                        self.reloadSurfacesFromStore()
                        // 若发送期间卡片内容或状态已变更，补发一次 PATCH
                        if updated.updatedAt > snapshotUpdatedAt
                            && (updated.status != surface.status
                                || updated.components != surface.components
                                || updated.data != surface.data)
                            || updated.imReplyText != surface.imReplyText {
                            self.patchSurfaceToIM(updated, source: source, messageId: messageId)
                        }
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.sendingIMSurfaceIds.remove(surface.id)
                    self?.toast(L(
                        "发送\(source.channelKind.displayName)卡片失败：\(error.localizedDescription)",
                        "Failed to send \(source.channelKind.displayName) card: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }

    private func patchSurfaceToIM(_ surface: BotSurface, source: IMMessageSource, messageId: String) {
        let manager = imManager
        Task { [weak self] in
            do {
                try await manager.updateCard(
                    botId: surface.botId,
                    channelId: source.channelId,
                    messageId: messageId,
                    surface: surface
                )
            } catch {
                await MainActor.run { [weak self] in
                    self?.toast(L(
                        "更新\(source.channelKind.displayName)卡片失败：\(error.localizedDescription)",
                        "Failed to update \(source.channelKind.displayName) card: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }

    /// 处理飞书卡片回调（card.action.trigger）：在 3 秒 ACK 预算内完成落盘与双端联动
    func handleIncomingIMCardAction(
        _ event: IMCardActionEvent,
        forBotId botId: String
    ) -> IMCardActionResponse? {
        guard let surface = store.surface(id: event.surfaceId), surface.botId == botId else {
            return IMCardActionResponse(toastType: "warning", toastContent: "卡片已失效")
        }

        guard surface.status == .active else {
            let notice = surface.status == .resolved ? "该卡片已提交" : "该卡片已取消"
            return IMCardActionResponse(toastType: "info", toastContent: notice, updatedSurface: surface)
        }

        let mergedData = Self.mergeFormData(
            event.formData,
            into: surface.data,
            components: surface.components
        )
        let record = SurfaceActionRecord(
            name: event.actionName,
            context: event.context,
            data: mergedData ?? event.formData
        )

        do {
            guard let updated = try store.updateSurface(id: surface.id, { current in
                current.lastAction = record
                if let mergedData { current.data = mergedData }
                if current.imMessageId == nil, !event.messageId.isEmpty {
                    current.imMessageId = event.messageId
                }
                if current.mode == .blocking {
                    current.status = .resolved
                }
            }) else {
                return IMCardActionResponse(toastType: "warning", toastContent: "卡片已失效")
            }

            // 飞书侧已由本次 ACK 刷新或触发，记录 updatedAt 避免重复 PATCH
            syncedIMSurfaceUpdatedAt[updated.id] = updated.updatedAt
            reloadSurfacesFromStore()
            emit(.clearNotifications(botId: updated.botId))

            if updated.mode == .blocking {
                return IMCardActionResponse(
                    toastType: "success",
                    toastContent: "已提交（\(event.actionName)）",
                    updatedSurface: updated
                )
            }

            // interactive 卡片：携带原 imSource 向对应 Bot 投递结构化回调任务
            if let bot = bots.first(where: { $0.id == updated.botId }) {
                let callbackSource = updated.imSource ?? IMMessageSource(
                    channelId: event.channelId,
                    channelKind: event.channelKind,
                    chatId: event.chatId,
                    messageId: event.messageId,
                    chatType: .direct
                )
                dispatchInteractiveSurfaceCallback(
                    surface: updated,
                    record: record,
                    to: bot,
                    imSource: callbackSource
                )
            }
            return IMCardActionResponse(toastType: "info", toastContent: "已收到，处理中")
        } catch {
            return IMCardActionResponse(toastType: "error", toastContent: "提交失败，请重试")
        }
    }

    /// 将飞书表单提交数据合并到 Surface 既有 dataModel，并将单选 ChoicePicker 的 String 值归一化为单元素数组
    private static func mergeFormData(
        _ incoming: [String: A2UIValue]?,
        into existing: [String: A2UIValue]?,
        components: [[String: A2UIValue]]
    ) -> [String: A2UIValue]? {
        guard let incoming, !incoming.isEmpty else { return existing }
        let choicePickerPaths = Set(components.compactMap { comp -> String? in
            guard case .string("ChoicePicker") = comp["component"],
                  case .object(let valObj) = comp["value"],
                  case .string(let path) = valObj["@path"] else {
                return nil
            }
            return path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        })

        var merged = existing ?? [:]
        deepMerge(incoming, into: &merged, prefix: "", choicePickerPaths: choicePickerPaths)
        return merged
    }

    private static func deepMerge(
        _ source: [String: A2UIValue],
        into target: inout [String: A2UIValue],
        prefix: String,
        choicePickerPaths: Set<String>
    ) {
        for (key, value) in source {
            let fullPath = prefix.isEmpty ? key : "\(prefix)/\(key)"
            if case .object(let srcDict) = value, case .object(var dstDict) = target[key] {
                deepMerge(srcDict, into: &dstDict, prefix: fullPath, choicePickerPaths: choicePickerPaths)
                target[key] = .object(dstDict)
            } else if choicePickerPaths.contains(fullPath), case .string(let single) = value {
                target[key] = .array([.string(single)])
            } else {
                target[key] = value
            }
        }
    }
}
