import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - 交互卡片、任务投递与结束判定

extension BotEngine {
    /// 过程步骤写入队列（串行，保证同一任务的步骤按上报顺序落盘）
    private static let stepWriteQueue = DispatchQueue(label: "com.maskzh.LuluBot.stepWrite", qos: .utility)

    // MARK: - 交互卡片

    /// 从持久化存储刷新所有 BotSurface，提醒新到达的 blocking 卡片并同步到 IM
    func reloadSurfacesFromStore() {
        let nextSurfaces = store.loadSurfaces()
        guard surfaces != nextSurfaces else { return }
        surfaces = nextSurfaces
        let pendingBlocking = nextSurfaces.filter { $0.mode == .blocking && $0.status == .active }
        if hasInitializedSurfaces {
            for surface in pendingBlocking where !knownBlockingSurfaceIds.contains(surface.id) {
                if let bot = bots.first(where: { $0.id == surface.botId }) {
                    notify(.question(title: surface.title ?? L("交互卡片", "Interactive Card")), bot: bot)
                }
            }
        }
        knownBlockingSurfaceIds = Set(pendingBlocking.map(\.id))
        syncSurfacesToIM(nextSurfaces, isInitialLoad: !hasInitializedSurfaces)
    }

    /// 提交 A2UI 卡片上的用户交互动作：
    /// - blocking：标记 resolved 并记录 lastAction/data，等待中的 lulubot-mcp 随即返回并保留记录留痕
    /// - interactive：记录 lastAction/data 并向对应 Bot 投递结构化回调任务
    public func submitSurfaceAction(
        _ surface: BotSurface,
        actionName: String,
        context: [String: A2UIValue]?,
        data: [String: A2UIValue]?
    ) {
        let record = SurfaceActionRecord(name: actionName, context: context, data: data)
        do {
            _ = try store.updateSurface(id: surface.id) { current in
                current.lastAction = record
                if let data { current.data = data }
                if current.mode == .blocking {
                    current.status = .resolved
                }
            }
            reloadSurfacesFromStore()
            markConversationReadToLatest(surface.botId)
            emit(.clearNotifications(botId: surface.botId))
        } catch {
            toast(L("提交失败：\(error.localizedDescription)", "Submit failed: \(error.localizedDescription)"), conversationId: surface.botId)
            return
        }

        guard surface.mode == .interactive,
              let bot = bots.first(where: { $0.id == surface.botId }) else {
            return
        }
        dispatchInteractiveSurfaceCallback(surface: surface, record: record, to: bot)
    }

    /// 取消/不回答交互卡片（blocking 卡片返回取消提示并保留留痕）
    public func dismissSurface(_ surface: BotSurface) {
        _ = try? store.updateSurface(id: surface.id) { current in
            current.status = .dismissed
        }
        reloadSurfacesFromStore()
        markConversationReadToLatest(surface.botId)
        emit(.clearNotifications(botId: surface.botId))
    }

    /// 任务终态（取消/失败）收口该任务遗留的活跃 blocking 卡片，避免浮层持续挡住输入框
    func dismissActiveBlockingSurfaces(forEndedTask task: DispatchTask) {
        let hasOtherPending = tasks.contains { $0.botId == task.botId && $0.status.isPending }
        if (try? store.dismissActiveBlockingSurfaces {
            $0.taskId == task.id || (!hasOtherPending && $0.taskId == nil && $0.botId == task.botId)
        }) == true {
            reloadSurfacesFromStore()
        }
    }

    /// 将 interactive 卡片的按钮点击包装成结构化回调任务投递给对应 Bot
    func dispatchInteractiveSurfaceCallback(
        surface: BotSurface,
        record: SurfaceActionRecord,
        to bot: Bot,
        imSource: IMMessageSource? = nil
    ) {
        var payload: [String: A2UIValue] = [
            "surface_id": .string(surface.id),
            "action": .string(record.name)
        ]
        if let context = record.context {
            payload["context"] = .object(context)
        }
        if let data = record.data {
            payload["data"] = .object(data)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadJSON = (try? encoder.encode(payload))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        let prompt = BotMessageEnvelope.element("action", [("surface_id", surface.id), ("name", record.name)], body: payloadJSON)
        let cardTitle = surface.title ?? surface.id
        let displayPrompt = L("卡片操作：\(cardTitle) · \(record.name)", "Card action: \(cardTitle) · \(record.name)")

        do {
            let task = try store.writeTask(
                for: bot,
                prompt: prompt,
                displayPrompt: displayPrompt,
                imSource: imSource,
                isSystemEvent: true
            )
            reloadTasksFromStore()
            deliver(task: task, to: bot)
        } catch {
            toast(L("卡片回调投递失败：\(error.localizedDescription)", "Card callback failed: \(error.localizedDescription)"), conversationId: bot.id)
        }
    }

    // MARK: - 任务投递

    /// 用户在桌面端给 Bot 发消息：该 Bot 有用户发起、尚未回复的任务时并入为补充，否则新建任务
    /// - sendNow：补充要立即发送（单聊专用）；没有进行中任务时等同普通发送
    public func dispatchUserMessage(
        to bot: Bot,
        prompt: String,
        displayPrompt: String,
        segments: [MessageSegment]?,
        attachments: MessageAttachments = MessageAttachments(),
        sendNow: Bool = false
    ) throws {
        markConversationReadToLatest(bot.id)
        reloadTasksFromStore()
        completeRepliedTasks()
        // 不并入 IM 渠道发起的任务，避免回复错发
        let running = tasks.first { $0.botId == bot.id && $0.status == .running && $0.fromBotId == nil && $0.imSource == nil && $0.groupId == nil && ($0.reply == nil || !$0.followUps.isEmpty) }
        if let running,
           let (updated, followUp) = try store.appendFollowUp(
               toTask: running.id,
               for: bot,
               prompt: prompt,
               displayPrompt: displayPrompt,
               segments: segments,
               attachments: attachments,
               sendNow: sendNow
           ) {
            reloadTasksFromStore()
            deliverFollowUp(followUp, of: updated, to: bot)
        } else {
            let task = try store.writeTask(
                for: bot,
                prompt: prompt,
                displayPrompt: displayPrompt,
                segments: segments,
                attachments: attachments
            )
            deliver(task: task, to: bot)
        }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    public func retryTask(_ task: DispatchTask) {
        guard let bot = bots.first(where: { $0.id == task.botId }) else { return }
        deliver(task: task, to: bot)
    }

    /// 停止当前任务：标记已停止，并通过 herdr-core interrupt 向运行中的 Agent 终端发送停止中断
    public func cancelTask(_ task: DispatchTask) {
        let updated = finishTask(task.id) {
            $0.status = .cancelled
            $0.completedAt = Date()
        }
        dismissActiveBlockingSurfaces(forEndedTask: updated ?? task)
        if let bot = bots.first(where: { $0.id == task.botId }).map({ dispatcher.session(of: $0, groupId: task.groupId) }) {
            let runtime = runtime
            Task.detached { [weak self] in
                try? runtime.interrupt(bot: bot)
                await self?.refreshBotStates(terminalName: bot.herdrSessionName)
            }
        }
    }

    /// 停止对话里所有进行中的任务（群聊为全部成员）
    public func stopConversation(_ conversationId: String) {
        for task in tasks where (task.groupId ?? task.botId) == conversationId && task.status.isPending {
            cancelTask(task)
        }
    }

    func deliver(task: DispatchTask, to bot: Bot) {
        if task.groupId == nil {
            activeMainScheduleIds.removeValue(forKey: bot.id)
            finishedTaskWorkingTurns.removeValue(forKey: bot.id)
        }
        _ = try? store.updateTask(id: task.id) {
            $0.status = .running
            $0.errorMessage = nil
            $0.completedAt = nil
            // 基线在送达后由 dispatcher 写入；送达前不做结束判定
            $0.awaitTurnAfter = nil
            $0.replyReminded = false
        }
        markWorking(bot)
        let dispatcher = dispatcher
        sendInBackground(taskId: task.id, terminalName: dispatcher.session(of: bot, groupId: task.groupId).herdrSessionName) {
            try await dispatcher.deliver(task: task, to: bot)
        }
    }

    func deliverFollowUp(_ followUp: TaskFollowUp, of task: DispatchTask, to bot: Bot) {
        if task.groupId == nil {
            finishedTaskWorkingTurns.removeValue(forKey: bot.id)
        }
        markWorking(bot)
        let dispatcher = dispatcher
        sendInBackground(taskId: task.id, terminalName: dispatcher.session(of: bot, groupId: task.groupId).herdrSessionName) {
            try await dispatcher.deliverFollowUp(followUp, of: task, to: bot)
        }
    }

    /// 投递瞬间立即点亮状态点，保留已有 herdr 遥测字段
    private func markWorking(_ bot: Bot) {
        reloadTasksFromStore()
        var working = botStatuses[bot.id] ?? .offline
        working.state = .working
        working.activeScheduleId = activeMainScheduleIds[bot.id]
        if botStatuses[bot.id] != working {
            botStatuses[bot.id] = working
        }
    }

    private func sendInBackground(taskId: String, terminalName: String, _ send: @escaping @Sendable () async throws -> Void) {
        Task.detached { [weak self] in
            do {
                try await send()
                await self?.reloadTasksFromStore()
            } catch {
                await self?.failTask(taskId, reason: error.localizedDescription)
            }
            await self?.refreshBotStates(terminalName: terminalName)
        }
    }

    // MARK: - 任务结束判定（收到回复即完成；没有回复时以 herdr 的 turn 兜底）

    /// 已收到回复的进行中任务：立即完成，不等本轮收尾
    /// 无追发的任务收到 reply 即可提前完成；带追发的单聊任务需等 Agent 回合真正落定，避免误杀排队中的追发
    private func canCompleteImmediatelyOnReply(_ task: DispatchTask) -> Bool {
        task.reply != nil && (task.groupId != nil || task.fromBotId != nil || task.followUps.isEmpty)
    }

    func completeRepliedTasks() {
        for task in tasks where task.status == .running && canCompleteImmediatelyOnReply(task) {
            completeTask(task)
        }
    }

    /// 会话状态刷新后判定它的进行中任务：本轮结束即完成，没有任何回复则提醒一次后失败；Agent 退出或报错则失败
    /// - groupId：nil 为单聊会话，否则为该 Bot 在这个群里的会话（各会话只判定自己的任务）
    func settlePendingTasks(botId: String, groupId: String? = nil, status: BotRuntimeStatus) {
        for task in tasks where task.botId == botId && task.groupId == groupId && task.status == .running {
            if canCompleteImmediatelyOnReply(task) {
                completeTask(task)
                continue
            }
            switch task.turnProgress(with: status) {
            case .inProgress:
                turnSettleChecks.removeValue(forKey: task.id)?.cancel()
            case .settling(let remaining):
                guard turnSettleChecks[task.id] == nil, let bot = bots.first(where: { $0.id == botId }) else { continue }
                let terminalName = dispatcher.session(of: bot, groupId: groupId).herdrSessionName
                turnSettleChecks[task.id] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(remaining + 0.1))
                    guard !Task.isCancelled else { return }
                    self?.turnSettleChecks.removeValue(forKey: task.id)
                    await self?.refreshBotStates(terminalName: terminalName)
                }
            case .ended:
                // 回复可能刚写入，先取最新记录再判定
                guard let latest = store.loadTasks().first(where: { $0.id == task.id }), latest.status == .running else { continue }
                if latest.reply != nil {
                    completeTask(latest)
                } else if !latest.replyReminded, let bot = bots.first(where: { $0.id == botId }) {
                    remindReply(latest, bot: bot)
                } else {
                    failTask(task.id, reason: L("Agent 结束了工作，但没有回复（可打开终端查看会话）", "The agent finished without replying (open Terminal to inspect the session)"))
                }
            case .agentExited:
                failTask(task.id, reason: L("Agent 已退出，请重试", "The agent exited. Please retry."))
            case .failed(let reason):
                failTask(task.id, reason: reason)
            }
        }
    }

    /// 兜底：本轮结束却没有回复时提醒 Agent 一次，等它下一轮的回复
    private func remindReply(_ task: DispatchTask, bot: Bot) {
        turnSettleChecks.removeValue(forKey: task.id)?.cancel()
        // 先同步标记，避免发送完成前的状态刷新重复提醒
        _ = try? store.updateTask(id: task.id) {
            $0.replyReminded = true
            $0.awaitTurnAfter = nil
        }
        reloadTasksFromStore()
        let dispatcher = dispatcher
        sendInBackground(taskId: task.id, terminalName: dispatcher.session(of: bot, groupId: task.groupId).herdrSessionName) {
            try await dispatcher.remindReply(for: task, to: bot)
        }
    }

    private func completeTask(_ task: DispatchTask) {
        guard let updated = finishTask(task.id, {
            $0.status = .completed
            $0.completedAt = Date()
        }) else { return }
        // 任务已结束，还没作答的 blocking 卡片不再有意义，按终态收口
        dismissActiveBlockingSurfaces(forEndedTask: updated)
        if updated.groupId != nil {
            finishGroupTask(updated)
        } else {
            forwardReplyIfNeeded(updated)
            forwardReplyToIMIfNeeded(updated)
        }
        // 仅桌面端直接面向用户的回复触发通知（群聊点开通知直达该群）
        if updated.notifiesReply,
           let summary = updated.reply?.text,
           let bot = bots.first(where: { $0.id == updated.botId }) {
            notify(.reply(summary: summary), bot: bot, conversationId: updated.groupId)
        }
    }

    /// 其他 Bot 发起的请求完成后，把回复作为新消息转交给发起方（转交的消息本身不再转交，避免往返循环）
    private func forwardReplyIfNeeded(_ task: DispatchTask) {
        guard let fromId = task.fromBotId,
              let requester = bots.first(where: { $0.id == fromId }),
              let summary = task.reply?.text else { return }
        do {
            let forwarded = try store.writeTask(
                for: requester,
                prompt: summary,
                displayPrompt: summary,
                senderBotId: task.botId
            )
            deliver(task: forwarded, to: requester)
        } catch {
            toast(L("转交「\(task.botName)」的回复失败：\(error.localizedDescription)", "Failed to forward reply from \"\(task.botName)\": \(error.localizedDescription)"), conversationId: requester.id)
        }
    }

    func failTask(_ taskId: String, reason: String) {
        guard let updated = finishTask(taskId, {
            $0.status = .failed
            $0.completedAt = Date()
            $0.errorMessage = reason
        }) else { return }
        dismissActiveBlockingSurfaces(forEndedTask: updated)
        if updated.groupId != nil {
            finishGroupTask(updated)
        } else {
            forwardFailureToIMIfNeeded(updated, reason: reason)
        }
        if let bot = bots.first(where: { $0.id == updated.botId }) {
            notify(.taskFailed(reason: reason), bot: bot, conversationId: updated.groupId)
        }
    }

    // MARK: - 任务过程记录

    /// 记录 Bot 进行中任务的一步过程：钩子上报的工具动作（Claude / agy）或 herdr 看到的前台命令（各 Agent 通用）
    func recordProcessStep(botId: String) {
        guard let task = tasks.first(where: { $0.botId == botId && $0.status == .running && ($0.reply == nil || !$0.followUps.isEmpty) }) else { return }
        var texts: [String] = []
        if let activity = botActivities[botId], activity.updatedAt >= task.createdAt,
           ![.thinking, .preparingReply].contains(activity.kind) {
            texts.append(activity.localizedMessage)
        }
        if botStatuses[botId]?.state == .working, let command = botStatuses[botId]?.foregroundCommand {
            texts.append(L("运行 \(command)", "Running \(command)"))
        }
        let newTexts = texts.filter { $0 != task.steps.last?.text }
        guard !newTexts.isEmpty else { return }
        // 写入要在跨进程锁内全量读写 tasks.json（数百条时约 20ms），放到后台串行执行；
        // 主线程只合并返回的 steps，不再全量解码刷新
        let store = store, taskId = task.id
        Self.stepWriteQueue.async { [weak self] in
            var latest: DispatchTask?
            for text in newTexts {
                if let updated = try? store.appendStep(toTask: taskId, text: text) { latest = updated }
            }
            guard let latest else { return }
            Task { @MainActor [weak self] in self?.applyStepsUpdate(latest) }
        }
    }

    /// 结束任务的公共收尾：原子更新记录、取消确认期复查、刷新列表与状态点
    @discardableResult
    private func finishTask(_ taskId: String, _ mutate: (inout DispatchTask) -> Void) -> DispatchTask? {
        turnSettleChecks.removeValue(forKey: taskId)?.cancel()
        let updated = try? store.updateTask(id: taskId) { task in
            mutate(&task)
            // 终态时固化当时的 Agent 绑定，后续切换 Agent 不影响旧任务
            if let bot = bots.first(where: { $0.id == task.botId }) {
                captureTerminalAgentBinding(on: &task, bot: bot)
            }
        }
        reloadTasksFromStore()
        if let updated {
            archiveTopicTaskIfNeeded(updated)
            clearWorkingBadgeIfIdle(for: updated)
        }
        return updated ?? nil
    }

    /// 任务结束或取消后若该 Bot 无其他进行中任务，立即把状态点切回 idle，并记录同轮 turn 避免被收尾 working 顶回
    private func clearWorkingBadgeIfIdle(for task: DispatchTask) {
        let botId = task.botId
        if task.groupId == nil,
           activeMainScheduleIds[botId] == nil,
           !tasks.contains(where: { $0.botId == botId && $0.groupId == nil && $0.status.isPending }),
           let turn = botStatuses[botId]?.turn ?? task.awaitTurnAfter {
            finishedTaskWorkingTurns[botId] = turn
        }
        guard !tasks.contains(where: { $0.botId == botId && $0.status.isPending }) else { return }
        botActivities.removeValue(forKey: botId)
        activityBridge.clear(botId: botId)
        if var existing = botStatuses[botId], existing.state == .working {
            existing.state = .idle
            botStatuses[botId] = existing
        }
        if let bot = bots.first(where: { $0.id == botId }) {
            Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
        }
    }
}
