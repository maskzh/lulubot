import AgentBotCore
import Foundation

// MARK: - 任务投递、回写、Bot 交互回应与系统能力桥接

extension AppState {
    /// 并发执行来自 agentbot-mcp 的 Mac 系统能力调用（避免单个权限弹窗阻塞其他工具）
    func processPendingSystemActions() async {
        let requests = systemBridge.consumePendingRequests()
        for request in requests {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let response = await self.systemService.execute(request: request, settings: self.featureSettings)
                self.systemBridge.writeResponse(response)
                self.permissions.refresh()
            }
        }
    }

    // MARK: - 处理 Bot 的提问与授权

    /// 提交 ask_user 问卷的回答（等待中的 agentbot-mcp 读取后返回给 Agent）
    func answerQuestion(_ question: BotQuestion, answers: [[String]]) {
        do {
            try store.answerQuestion(id: question.id, answers: answers)
            questions = store.loadQuestions()
            knownPendingQuestionIds = Set(questions.filter { $0.answers == nil }.map(\.id))
            notifications.clearNotifications(for: question.botId)
        } catch {
            statusBanner = L("提交失败：\(error.localizedDescription)", "Submit failed: \(error.localizedDescription)")
        }
    }

    /// 不回答，关闭问卷（Agent 会收到「用户没有回答」）
    func dismissQuestion(_ question: BotQuestion) {
        try? store.removeQuestion(id: question.id)
        questions = store.loadQuestions()
        knownPendingQuestionIds = Set(questions.filter { $0.answers == nil }.map(\.id))
        notifications.clearNotifications(for: question.botId)
    }

    /// 回答 Bot 的提问
    func answerBlocked(_ bot: Bot, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try runtime.answer(bot: bot, text: trimmed)
            notifications.clearNotifications(for: bot.id)
        } catch {
            statusBanner = L("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)")
        }
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }

    /// 批准（回车确认当前选项）或拒绝（Esc）
    func respondToPermission(_ bot: Bot, allow: Bool) {
        try? runtime.pressKeys(bot: bot, keys: [allow ? "enter" : "esc"])
        notifications.clearNotifications(for: bot.id)
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }

    // MARK: - 任务投递与回写

    func dispatchDraft(for targetBot: Bot? = nil) {
        guard let bot = targetBot ?? selectedBot else {
            statusBanner = L("请先创建一个 Bot", "Create a Bot first")
            return
        }
        let currentDraft = draft(for: bot.id)
        let trimmed = Self.trimmedSegments(currentDraft.segments)
        let envelope = contextEnvelope(for: bot.id)
        guard trimmed.hasContent || envelope.hasPayload else {
            statusBanner = L("请输入指令或附加内容", "Enter a message or attach content")
            return
        }

        let displayPrompt = trimmed.plainText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 汇总内联能力/技能/Bot 标签（以及手动敲入的纯文本 @ 引用），生成结构化能力提示
        let catalog = buildMentionCatalog(for: bot)
        let hintByRef = Dictionary(catalog.compactMap { item in item.agentHint.map { (item.referenceName, $0) } }, uniquingKeysWith: { first, _ in first })
        var seenHints = Set<String>()
        var prefixes: [String] = []
        func appendHint(_ hint: String) {
            if seenHints.insert(hint).inserted { prefixes.append(hint) }
        }
        for token in trimmed.inlineTokens {
            guard let ref = token.referenceName else { continue }
            if let custom = hintByRef[ref] {
                appendHint(custom)
            } else {
                switch token.kind {
                case .skill: appendHint("使用技能 \(ref)")
                case .bot: appendHint("与 Bot「\(ref)」协作（send_message）")
                case .reminders, .calendar, .notes, .shortcuts, .memory, .tool:
                    appendHint("使用工具 \(ref)")
                default: break
                }
            }
        }
        let plainMentions = MentionParser.extractMentions(in: displayPrompt, catalog: catalog)
        for item in plainMentions {
            if let custom = item.agentHint {
                appendHint(custom)
            } else {
                switch item.category {
                case .skill: appendHint("使用技能 \(item.referenceName)")
                case .tool: appendHint("使用工具 \(item.referenceName)")
                case .bot: appendHint("与 Bot「\(item.referenceName)」协作（send_message）")
                }
            }
        }

        let basePrompt = displayPrompt.isEmpty ? "请分析附带的上下文内容并给出简明结论。" : displayPrompt
        let effectivePrompt = prefixes.isEmpty ? basePrompt : "[\(prefixes.joined(separator: "、"))] \(basePrompt)"

        isDispatching = true
        statusBanner = nil
        do {
            let task = try store.writeInboxBundle(
                for: bot,
                prompt: effectivePrompt,
                displayPrompt: displayPrompt,
                segments: trimmed.isEmpty ? nil : trimmed,
                context: envelope
            )
            var cleared = ComposerDraft(botKey: bot.id, segments: [], revision: currentDraft.revision + 1)
            cleared.botKey = bot.id
            draftsByBot[bot.id] = cleared
            contextsByBot[bot.id] = ContextEnvelope()
            isDispatching = false
            deliver(task: task, to: bot)
        } catch {
            isDispatching = false
            statusBanner = L("投递失败：\(error.localizedDescription)", "Delivery failed: \(error.localizedDescription)")
        }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask) {
        guard let bot = bots.first(where: { $0.id == task.botId }) else { return }
        var retried = task
        retried.errorMessage = nil
        retried.completedAt = nil
        deliver(task: retried, to: bot, watchSince: Date())
    }

    /// 停止当前任务：停止等待结果，并通过 herdr-core interrupt 向运行中的 Agent 终端发送停止中断
    func cancelTask(_ task: DispatchTask) {
        resultWatcher.stopWatching(taskId: task.id)
        var updated = task
        updated.status = .cancelled
        updated.completedAt = Date()
        try? store.upsertTask(updated)
        reloadTasksFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)

        if let bot = bots.first(where: { $0.id == task.botId }) {
            let runtime = runtime
            Task.detached { [weak self] in
                try? runtime.interrupt(bot: bot)
                await self?.refreshBotStates(terminalName: bot.herdrSessionName)
            }
        }
    }

    func deliver(task: DispatchTask, to bot: Bot, watchSince: Date? = nil) {
        var running = task
        running.status = .running
        try? store.upsertTask(running)
        reloadTasksFromStore()
        // 投递瞬间立即点亮状态点，保留已有 herdr 遥测字段
        if botStatuses[bot.id]?.state != .working {
            var working = botStatuses[bot.id] ?? .offline
            working.state = .working
            botStatuses[bot.id] = working
        }
        resultWatcher.watch(running, since: watchSince)

        let dispatcher = dispatcher
        Task.detached { [weak self] in
            do {
                try await dispatcher.deliver(task: running, to: bot)
            } catch {
                await MainActor.run { self?.failTask(running, error: error) }
            }
            await self?.refreshBotStates(terminalName: bot.herdrSessionName)
        }
    }

    func completeTask(_ task: DispatchTask, resultText: String) {
        var updated = task
        updated.status = .completed
        updated.completedAt = Date()
        updated.resultSummary = resultText
        try? store.upsertTask(updated)
        reloadTasksFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)
        forwardReplyIfNeeded(updated)
        // Bot 间协作中转的内部回复不重复打扰用户，仅直接面向用户的回复触发通知
        if updated.fromBotId == nil, let bot = bots.first(where: { $0.id == updated.botId }) {
            notifications.notify(.reply(summary: resultText), bot: bot)
        }
    }

    /// 其他 Bot 发起的请求完成后，把结论作为新消息转交给发起方（转交的消息本身不再转交，避免往返循环）
    private func forwardReplyIfNeeded(_ task: DispatchTask) {
        guard let fromId = task.fromBotId,
              let requester = bots.first(where: { $0.id == fromId }),
              let summary = task.resultSummary else { return }
        do {
            let forwarded = try store.writeInboxBundle(
                for: requester,
                prompt: "[来自 Bot \(task.botName) 的回复] \(summary)",
                displayPrompt: "「\(task.botName)」回复：\(summary)",
                context: ContextEnvelope()
            )
            deliver(task: forwarded, to: requester)
        } catch {
            statusBanner = L("转交「\(task.botName)」的回复失败：\(error.localizedDescription)", "Failed to forward reply from \"\(task.botName)\": \(error.localizedDescription)")
        }
    }

    func failTask(_ task: DispatchTask, error: Error) {
        resultWatcher.stopWatching(taskId: task.id)
        var updated = task
        updated.status = .failed
        updated.completedAt = Date()
        updated.errorMessage = error.localizedDescription
        try? store.upsertTask(updated)
        reloadTasksFromStore()
        clearWorkingBadgeIfIdle(botId: task.botId)
        if let bot = bots.first(where: { $0.id == updated.botId }) {
            notifications.notify(.taskFailed(reason: error.localizedDescription), bot: bot)
        }
    }

    /// 任务结束或取消后若该 Bot 无其他进行中任务，立即把状态点切回 idle，保留已有 herdr 遥测字段
    private func clearWorkingBadgeIfIdle(botId: String) {
        guard !tasks.contains(where: { $0.botId == botId && $0.status.isPending }) else { return }
        botActivities.removeValue(forKey: botId)
        activityBridge.clear(botId: botId, postNotification: false)
        if var existing = botStatuses[botId], existing.state == .working {
            existing.state = .idle
            botStatuses[botId] = existing
        }
        if let bot = bots.first(where: { $0.id == botId }) {
            Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
        }
    }
}

struct TaskTimeoutError: LocalizedError {
    var errorDescription: String? {
        let mins = Int(ResultWatcher.resultTimeoutSeconds / 60)
        return L(
            "等待结果超过 \(mins) 分钟，任务已标记为失败（可打开终端查看会话）",
            "Timed out after \(mins) minutes waiting for a reply (open Terminal to inspect session)"
        )
    }
}
