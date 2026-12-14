import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - 原生托管定时任务调度与管理

extension BotEngine {
    /// 定时任务到期检查周期（秒）：同时兜底同步 schedules.json 的外部变更
    private static let scheduleCheckIntervalSeconds: Double = 5

    func reloadSchedulesFromStore(reconcileExternalDeactivations: Bool = true) {
        let previous = schedules
        let next = store.loadSchedules()
        if previous != next {
            schedules = next
            if reconcileExternalDeactivations {
                reconcileExternalScheduleDeactivations(previous: previous, current: next)
            }
        }
    }

    /// 供运行时状态刷新判断会话是否仍处于活跃执行/阻塞/报错态（决定是否保留 activeScheduleId）
    static func hasActiveScheduleStatus(_ status: BotRuntimeStatus) -> Bool {
        switch status.state {
        case .working, .running, .blocked:
            return true
        case .idle:
            return ScheduleAlertTracker.normalizedErrorMessage(from: status) != nil
        case .offline:
            return false
        }
    }

    /// 启动轻量调度循环：定期检查到期任务、同步外部进程写入，并按间隔回收空闲会话
    func startScheduleLoop() {
        scheduleLoopTask?.cancel()
        scheduleLoopTask = Task { @MainActor [weak self] in
            // 启动后先检查一次已到期任务
            self?.checkDueSchedules()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.scheduleCheckIntervalSeconds))
                guard !Task.isCancelled, let self else { return }
                self.reloadSchedulesFromStore()
                self.checkDueSchedules()
                self.reclaimIdleSessionsIfDue()
            }
        }
    }

    /// 所有独立定时任务及其后台会话（只含仍存在的 Bot）
    func isolatedScheduleSessions() -> [(schedule: BotSchedule, bot: Bot, session: Bot)] {
        let botById = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        return schedules.compactMap { schedule in
            guard schedule.sessionMode == .isolated, let bot = botById[schedule.botId] else { return nil }
            return (schedule, bot, bot.scheduleSession(for: schedule, hasConversation: false))
        }
    }

    /// 扫描并触发所有已到期定时任务（触发前先在文件锁内复核并推进状态，同一任务上一轮未结束时不重叠投递）
    func checkDueSchedules(now: Date = Date()) {
        let dueItems = schedules.filter { $0.isDue(at: now) && !firingScheduleIds.contains($0.id) }
        for item in dueItems {
            guard let bot = bots.first(where: { $0.id == item.botId }) else {
                _ = try? store.updateSchedule(id: item.id) { current in
                    current.enabled = false
                    current.nextFireAt = nil
                    current.lastStatus = .failed(message: L("目标 Bot 不存在", "Target Bot not found"))
                }
                reloadSchedulesFromStore()
                continue
            }

            if isScheduleStillRunning(item, of: bot) {
                if case .cron = item.kind {
                    // 上一轮尚未结束：跳过本次重叠周期并顺延下次触发时间，避免排队锁死在「执行中」
                    _ = try? store.updateSchedule(id: item.id) { current in
                        guard current.isDue(at: now) else { return }
                        current.skipOverlappedTick(at: now)
                    }
                    reloadSchedulesFromStore()
                }
                // 一次性任务：暂缓到会话空闲后再触发，不丢任务
                continue
            }

            firingScheduleIds.insert(item.id)
            // 在文件锁内再次确认任务仍处于启用且到期态，防止与暂停/删除请求竞态覆写
            var shouldDeliver = false
            var rotated = false
            let updated = try? store.updateSchedule(id: item.id) { current in
                guard current.isDue(at: now) else { return }
                current.advanceOnFire(at: now)
                rotated = current.beginSessionRound()
                shouldDeliver = true
            }
            reloadSchedulesFromStore()
            guard shouldDeliver else {
                firingScheduleIds.remove(item.id)
                continue
            }
            deliverScheduledTrigger(for: updated ?? item, to: bot, rotated: rotated, toastOnError: false)
        }
    }

    /// 手动立即执行指定定时任务：不影响正常 Cron 周期（仅更新最近执行时间、次数、轮次与状态）
    public func runScheduleNow(_ schedule: BotSchedule) {
        guard let bot = bots.first(where: { $0.id == schedule.botId }) else {
            toast(L("目标 Bot 不存在", "Target Bot not found"))
            return
        }
        guard !firingScheduleIds.contains(schedule.id) else { return }
        firingScheduleIds.insert(schedule.id)

        var rotated = false
        let updated = try? store.updateSchedule(id: schedule.id) { current in
            current.recordManualRun(at: Date())
            rotated = current.beginSessionRound()
        }
        reloadSchedulesFromStore()
        toast(L("已触发定时任务「\(schedule.name)」", "Triggered scheduled task \"\(schedule.name)\""), conversationId: bot.id)
        deliverScheduledTrigger(for: updated ?? schedule, to: bot, rotated: rotated, toastOnError: true)
    }

    /// 切换定时任务的启用 / 暂停状态
    public func toggleScheduleEnabled(_ schedule: BotSchedule) {
        let current = store.schedule(id: schedule.id) ?? schedule
        let targetEnabled = !schedule.enabled
        let now = Date()
        let nextFireAt: Date?
        if !targetEnabled {
            nextFireAt = nil
        } else {
            switch current.kind {
            case .cron(let expr):
                guard let parsed = try? CronExpression(expr),
                      let next = parsed.nextFireDate(after: now) else {
                    toast(L("Cron 表达式无效，无法启用", "Invalid cron expression"), conversationId: schedule.botId)
                    return
                }
                nextFireAt = next
            case .once(let fireAt):
                guard fireAt > now else {
                    toast(L("一次性任务时间已过，无法重新启用", "One-time schedule is in the past"), conversationId: schedule.botId)
                    return
                }
                nextFireAt = fireAt
            }
        }

        _ = try? store.updateSchedule(id: current.id) { item in
            item.enabled = targetEnabled
            item.nextFireAt = nextFireAt
        }
        reloadSchedulesFromStore(reconcileExternalDeactivations: false)
        if !targetEnabled {
            handleScheduleDeactivated(current, deleted: false)
        }
    }

    public func deleteSchedule(_ schedule: BotSchedule) {
        let current = store.schedule(id: schedule.id) ?? schedule
        scheduleAlertTracker.remove(scheduleId: schedule.id)
        _ = try? store.deleteSchedule(id: schedule.id)
        reloadSchedulesFromStore(reconcileExternalDeactivations: false)
        handleScheduleDeactivated(current, deleted: true)
    }

    /// 停掉一条独立定时任务的后台会话；forgetConversation 为 true 时同时作废会话记录（删除任务、换 Agent 时），否则下次按会话 id 恢复
    func stopScheduleSession(for schedule: BotSchedule, of bot: Bot, forgetConversation: Bool) {
        let session = bot.scheduleSession(for: schedule, hasConversation: false)
        scheduleSessionStatuses.removeValue(forKey: schedule.id)
        if forgetConversation {
            let name = session.herdrSessionName
            try? store.removeAgentSessions { $0 == name }
        }
        guard stoppingScheduleIds.insert(schedule.id).inserted else { return }
        let runtime = runtime
        let scheduleId = schedule.id
        Task.detached { [weak self] in
            runtime.stop(bot: session)
            await MainActor.run {
                _ = self?.stoppingScheduleIds.remove(scheduleId)
            }
        }
    }

    /// 停掉 Bot 全部独立定时任务的后台会话并作废会话记录（删 Bot、切换定时任务 Agent 时调用）
    func stopScheduleSessions(of bot: Bot) {
        for schedule in schedules where schedule.botId == bot.id && schedule.sessionMode == .isolated {
            stopScheduleSession(for: schedule, of: bot, forgetConversation: true)
        }
        try? store.removeAgentSessions { Bot.isScheduleSessionName($0, base: bot.herdrSessionName) }
    }

    /// 合并一条独立定时任务会话的最新运行态：已暂停任务残留的空闲会话直接回收；会话进入阻塞/报错时提醒
    func applyScheduleSessionStatus(_ snapshot: BotRuntimeStatus, schedule: BotSchedule, bot: Bot, notifyTransition: Bool) {
        var status = snapshot
        status.title = nil
        let isActiveOrAlert = Self.hasActiveScheduleStatus(status)
        if !schedule.enabled, status.state == .idle, !isActiveOrAlert {
            stopScheduleSession(for: schedule, of: bot, forgetConversation: false)
            return
        }
        guard status.state != .offline else {
            scheduleSessionStatuses.removeValue(forKey: schedule.id)
            return
        }
        status.activeScheduleId = isActiveOrAlert ? schedule.id : nil
        let previousStatus = scheduleSessionStatuses[schedule.id]
        if previousStatus != status {
            scheduleSessionStatuses[schedule.id] = status
        }
        guard notifyTransition,
              let alert = ScheduleAlertTracker.sessionAlertTransition(from: previousStatus, to: status) else { return }
        switch alert {
        case .blocked(let prompt):
            notify(.scheduleSessionBlocked(prompt: prompt), bot: bot)
        case .error(let message):
            notify(.scheduleSessionError(message: message), bot: bot)
        }
    }

    /// 同一条定时任务的上一轮是否仍在执行（独立任务看自己的会话；主会话任务看主会话是否正被它占着）
    private func isScheduleStillRunning(_ schedule: BotSchedule, of bot: Bot) -> Bool {
        switch schedule.sessionMode {
        case .isolated:
            let state = scheduleSessionStatuses[schedule.id]?.state
            return state == .working || state == .blocked
        case .main:
            let status = botStatuses[bot.id]
            let isBusy = status?.state == .working || status?.state == .blocked
            return isBusy && (activeMainScheduleIds[bot.id] ?? status?.activeScheduleId) == schedule.id
        }
    }

    /// 外部工具（如 MCP schedule_update / schedule_delete）暂停或删除任务时，同步清理运行态并停掉会话
    private func reconcileExternalScheduleDeactivations(previous: [BotSchedule], current: [BotSchedule]) {
        let currentById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for old in previous {
            guard let updated = currentById[old.id] else {
                handleScheduleDeactivated(old, deleted: true)
                continue
            }
            // fireCount 未递增却由启用变为暂停，说明是外部显式暂停而非到期自动停用
            if old.enabled && !updated.enabled && old.fireCount == updated.fireCount {
                handleScheduleDeactivated(updated, deleted: false)
            }
        }
    }

    /// 暂停或删除定时任务后清理在途状态：独立任务直接停掉自己的会话（删除时作废会话记录）；主会话任务正在执行时中断主会话
    private func handleScheduleDeactivated(_ schedule: BotSchedule, deleted: Bool) {
        firingScheduleIds.remove(schedule.id)
        scheduleDeliveryGenerations[schedule.id, default: 0] &+= 1
        let botId = schedule.botId
        let bot = bots.first { $0.id == botId }

        switch schedule.sessionMode {
        case .isolated:
            if let bot {
                stopScheduleSession(for: schedule, of: bot, forgetConversation: deleted)
            } else {
                scheduleSessionStatuses.removeValue(forKey: schedule.id)
            }

        case .main:
            let isExplicitlyActive = activeMainScheduleIds[botId] == schedule.id || botStatuses[botId]?.activeScheduleId == schedule.id
            guard isExplicitlyActive else { return }
            activeMainScheduleIds.removeValue(forKey: botId)
            if var nextStatus = botStatuses[botId] {
                nextStatus.activeScheduleId = nil
                botStatuses[botId] = nextStatus
            }
            let hasPendingUserTask = tasks.contains { $0.botId == botId && $0.groupId == nil && $0.status.isPending }
            if !hasPendingUserTask, let bot {
                let runtime = runtime
                let terminalName = bot.herdrSessionName
                Task.detached { [weak self] in
                    try? runtime.interrupt(bot: bot)
                    await self?.refreshBotStates(terminalName: terminalName)
                }
            }
        }
    }

    /// 记录正在执行的定时任务归属并乐观更新对应会话状态，确保客户端立刻看到该行「执行中」
    private func markScheduleActive(_ schedule: BotSchedule, of bot: Bot) {
        switch schedule.sessionMode {
        case .isolated:
            var status = scheduleSessionStatuses[schedule.id] ?? .offline
            status.state = .working
            status.activeScheduleId = schedule.id
            scheduleSessionStatuses[schedule.id] = status
        case .main:
            activeMainScheduleIds[bot.id] = schedule.id
            finishedTaskWorkingTurns.removeValue(forKey: bot.id)
            var status = botStatuses[bot.id] ?? .offline
            status.state = .working
            status.activeScheduleId = schedule.id
            botStatuses[bot.id] = status
        }
    }

    /// 后台投递定时任务触发消息到目标会话（不创建 DispatchTask，不在对话流中伪造用户气泡）；
    /// rotated 为 true 时先停掉旧会话并作废会话记录，本轮在新会话中执行
    private func deliverScheduledTrigger(for schedule: BotSchedule, to bot: Bot, rotated: Bool, toastOnError: Bool) {
        let scheduleGen = scheduleDeliveryGenerations[schedule.id, default: 0]
        let previousSession: Bot? = rotated ? bot.scheduleSession(for: schedule, hasConversation: false) : nil
        if let previousSession {
            let name = previousSession.herdrSessionName
            try? store.removeAgentSessions { $0 == name }
        }
        let dispatcher = dispatcher
        let runtime = runtime
        let targetSession = dispatcher.targetSession(for: schedule, of: bot)
        // 没有可恢复的对话（新会话、会话记录被作废）时一定发完整 prompt
        let message = BotSchedule.formatTriggerMessage(
            for: schedule,
            includePrompt: schedule.needsFullPrompt || !targetSession.hasConversation
        )
        let scheduleId = schedule.id
        let scheduleName = schedule.name
        let terminalName = targetSession.herdrSessionName
        markScheduleActive(schedule, of: bot)

        Task.detached { [weak self] in
            if let previousSession {
                runtime.stop(bot: previousSession)
            }
            var deliveryError: String?
            do {
                try await dispatcher.deliverDirectMessage(message, to: targetSession)
            } catch {
                deliveryError = error.localizedDescription
            }

            let wasDeactivated = await MainActor.run { [weak self] () -> Bool in
                guard let self else { return true }
                self.firingScheduleIds.remove(scheduleId)
                // 投递期间被用户暂停或删除：丢弃本次结果，若已送达独立会话则停掉它
                if self.scheduleDeliveryGenerations[scheduleId, default: 0] != scheduleGen {
                    if deliveryError == nil, schedule.sessionMode == .isolated {
                        let deleted = !self.schedules.contains { $0.id == scheduleId }
                        self.stopScheduleSession(for: schedule, of: bot, forgetConversation: deleted)
                    }
                    return true
                }
                if let deliveryError {
                    switch schedule.sessionMode {
                    case .isolated:
                        self.scheduleSessionStatuses[scheduleId]?.activeScheduleId = nil
                    case .main:
                        if self.activeMainScheduleIds[bot.id] == scheduleId {
                            self.activeMainScheduleIds.removeValue(forKey: bot.id)
                        }
                    }
                    _ = try? self.store.updateSchedule(id: scheduleId) { current in
                        current.lastStatus = .failed(message: deliveryError)
                        // 指令可能没送到：下一轮重新下发完整 prompt
                        current.sessionRuns = 0
                    }
                    self.reloadSchedulesFromStore()
                    if toastOnError {
                        self.toast(L(
                            "触发定时任务「\(scheduleName)」失败：\(deliveryError)",
                            "Failed to trigger \"\(scheduleName)\": \(deliveryError)"
                        ), conversationId: bot.id)
                    } else if self.scheduleAlertTracker.recordDeliveryFailure(
                        scheduleId: scheduleId,
                        message: deliveryError
                    ) {
                        self.notify(
                            .scheduleFailed(scheduleId: scheduleId, scheduleName: scheduleName, reason: deliveryError),
                            bot: bot
                        )
                    }
                } else {
                    self.scheduleAlertTracker.recordDeliverySuccess(scheduleId: scheduleId)
                }
                return false
            }
            if !wasDeactivated {
                await self?.refreshBotStates(terminalName: terminalName)
            }
        }
    }
}
