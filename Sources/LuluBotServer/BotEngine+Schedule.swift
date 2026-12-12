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

    /// 启动轻量调度循环：定期检查到期任务、同步外部进程写入，并按间隔回收空闲主会话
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

    /// 扫描并触发所有已到期定时任务（触发前先在文件锁内复核并推进状态，且避免向已忙会话重叠投递）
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

            let busy = targetSessionBusyState(for: item, of: bot)
            if busy.isBusy {
                if busy.isSameSchedule, case .cron = item.kind {
                    // 上一轮尚未结束：跳过本次重叠周期并顺延下次触发时间，避免持续排队锁死在「执行中」
                    _ = try? store.updateSchedule(id: item.id) { current in
                        guard current.isDue(at: now) else { return }
                        current.skipOverlappedTick(at: now)
                    }
                    reloadSchedulesFromStore()
                    continue
                }
                if item.sessionMode == .isolated || busy.isSameSchedule {
                    // 其他独立任务占着 -sched 或一次性任务待执行：暂缓至会话空闲后再触发，不丢任务
                    continue
                }
            }

            firingScheduleIds.insert(item.id)
            // 在文件锁内再次确认任务仍处于启用且到期态，防止与暂停/删除请求竞态覆写
            var shouldDeliver = false
            let updated = try? store.updateSchedule(id: item.id) { current in
                guard current.isDue(at: now) else { return }
                current.advanceOnFire(at: now)
                shouldDeliver = true
            }
            reloadSchedulesFromStore()
            guard shouldDeliver else {
                firingScheduleIds.remove(item.id)
                continue
            }
            deliverScheduledTrigger(for: updated ?? item, to: bot, toastOnError: false)
        }
    }

    /// 手动立即执行指定定时任务：不影响正常 Cron 周期（仅更新最近执行时间、次数与状态）
    public func runScheduleNow(_ schedule: BotSchedule) {
        guard let bot = bots.first(where: { $0.id == schedule.botId }) else {
            toast(L("目标 Bot 不存在", "Target Bot not found"))
            return
        }
        guard !firingScheduleIds.contains(schedule.id) else { return }
        firingScheduleIds.insert(schedule.id)

        let updated = try? store.updateSchedule(id: schedule.id) { current in
            current.recordManualRun(at: Date())
        }
        reloadSchedulesFromStore()
        toast(L("已触发定时任务「\(schedule.name)」", "Triggered scheduled task \"\(schedule.name)\""), conversationId: bot.id)
        deliverScheduledTrigger(for: updated ?? schedule, to: bot, toastOnError: true)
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
            handleScheduleDeactivated(current)
        }
    }

    public func deleteSchedule(_ schedule: BotSchedule) {
        let current = store.schedule(id: schedule.id) ?? schedule
        schedulePromptTracker.remove(scheduleId: schedule.id, botId: schedule.botId)
        scheduleAlertTracker.remove(scheduleId: schedule.id)
        _ = try? store.deleteSchedule(id: schedule.id)
        reloadSchedulesFromStore(reconcileExternalDeactivations: false)
        handleScheduleDeactivated(current)
    }

    /// 停掉 Bot 的定时任务独立后台会话并清除记下的会话 id（删 Bot、切换 Agent、无独立定时任务时调用）
    func stopScheduleSession(of bot: Bot) {
        let session = bot.scheduleSession(hasConversation: false)
        let name = session.herdrSessionName
        activeIsolatedScheduleIds.removeValue(forKey: bot.id)
        scheduleSessionStatuses.removeValue(forKey: bot.id)
        schedulePromptTracker.clear(botId: bot.id, sessionMode: .isolated)
        try? store.removeAgentSessions { $0 == name }
        guard stoppingScheduleSessionBotIds.insert(bot.id).inserted else { return }
        let runtime = runtime
        let botId = bot.id
        Task.detached { [weak self] in
            runtime.stop(bot: session)
            await MainActor.run {
                _ = self?.stoppingScheduleSessionBotIds.remove(botId)
            }
        }
    }

    /// 判断目标会话是否正忙于执行任务，并识别是否为同一条定时任务
    private func targetSessionBusyState(for schedule: BotSchedule, of bot: Bot) -> (isBusy: Bool, isSameSchedule: Bool) {
        switch schedule.sessionMode {
        case .isolated:
            let status = scheduleSessionStatuses[bot.id]
            let isBusy = status?.state == .working || status?.state == .blocked
            guard isBusy else { return (false, false) }
            if let activeId = activeIsolatedScheduleIds[bot.id] ?? status?.activeScheduleId {
                return (true, activeId == schedule.id)
            }
            // 服务重启后尚未记录 activeScheduleId 时，仅剩单条已启用独立任务则归属同一任务
            let enabledIsolatedIds = schedules.filter {
                $0.botId == bot.id && $0.sessionMode == .isolated && $0.enabled
            }.map(\.id)
            return (true, enabledIsolatedIds == [schedule.id])
        case .main:
            let status = botStatuses[bot.id]
            let isBusy = status?.state == .working || status?.state == .blocked
            guard isBusy else { return (false, false) }
            let activeId = activeMainScheduleIds[bot.id] ?? status?.activeScheduleId
            return (true, activeId == schedule.id)
        }
    }

    /// 外部工具（如 MCP schedule_update / schedule_delete）暂停或删除正在执行的任务时，同步清理运行态并中断会话
    private func reconcileExternalScheduleDeactivations(previous: [BotSchedule], current: [BotSchedule]) {
        let currentById = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        for old in previous {
            guard let updated = currentById[old.id] else {
                handleScheduleDeactivated(old)
                continue
            }
            // fireCount 未递增却由启用变为暂停，说明是外部显式暂停而非到期自动停用
            if old.enabled && !updated.enabled && old.fireCount == updated.fireCount {
                handleScheduleDeactivated(updated)
            }
        }
    }

    /// 暂停或删除定时任务后，清理在途状态与活跃归属；若目标会话正运行该任务则中断（必要时强制停止），解除卡死
    private func handleScheduleDeactivated(_ schedule: BotSchedule) {
        firingScheduleIds.remove(schedule.id)
        scheduleDeliveryGenerations[schedule.id, default: 0] &+= 1
        let botId = schedule.botId
        let bot = bots.first { $0.id == botId }

        switch schedule.sessionMode {
        case .isolated:
            let hasAnyIsolated = schedules.contains {
                $0.botId == botId && $0.sessionMode == .isolated
            }
            if !hasAnyIsolated {
                if let bot {
                    stopScheduleSession(of: bot)
                } else {
                    activeIsolatedScheduleIds.removeValue(forKey: botId)
                    scheduleSessionStatuses.removeValue(forKey: botId)
                    schedulePromptTracker.clear(botId: botId, sessionMode: .isolated)
                }
                return
            }

            let status = scheduleSessionStatuses[botId]
            let isSessionBusy = status?.state == .working || status?.state == .running || status?.state == .blocked
            let isExplicitlyActive = activeIsolatedScheduleIds[botId] == schedule.id || status?.activeScheduleId == schedule.id
            let hasOtherEnabledIsolated = schedules.contains {
                $0.botId == botId && $0.id != schedule.id && $0.sessionMode == .isolated && $0.enabled
            }
            let shouldInterrupt = isExplicitlyActive || (isSessionBusy && !hasOtherEnabledIsolated)

            if isExplicitlyActive || !hasOtherEnabledIsolated {
                activeIsolatedScheduleIds.removeValue(forKey: botId)
                if var nextStatus = scheduleSessionStatuses[botId] {
                    if shouldInterrupt && (nextStatus.state == .working || nextStatus.state == .blocked) {
                        nextStatus.state = .idle
                        nextStatus.blocked = nil
                    }
                    nextStatus.activeScheduleId = nil
                    scheduleSessionStatuses[botId] = nextStatus
                }
            }
            if shouldInterrupt, let bot {
                interruptOrStopScheduleSession(for: bot)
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

    /// 中断运行中的独立后台定时会话；若中断后仍停留在执行中/阻塞态（如队列堆积），则停止终端彻底解除卡死
    private func interruptOrStopScheduleSession(for bot: Bot) {
        let session = bot.scheduleSession(hasConversation: false)
        let terminalName = session.herdrSessionName
        let runtime = runtime
        Task.detached { [weak self] in
            let interrupted = (try? runtime.interrupt(bot: session)) != nil
            if interrupted {
                let after = await runtime.queryStatus(for: session)
                if after.state == .working || after.state == .blocked {
                    runtime.stop(bot: session)
                }
            } else {
                runtime.stop(bot: session)
            }
            await self?.refreshBotStates(terminalName: terminalName)
        }
    }

    /// 记录正在执行的定时任务归属并乐观更新对应会话状态，确保客户端立刻看到归属到该行的「执行中」
    private func markScheduleActive(_ schedule: BotSchedule, of bot: Bot) {
        switch schedule.sessionMode {
        case .isolated:
            activeIsolatedScheduleIds[bot.id] = schedule.id
            var status = scheduleSessionStatuses[bot.id] ?? .offline
            status.state = .working
            status.activeScheduleId = schedule.id
            scheduleSessionStatuses[bot.id] = status
        case .main:
            activeMainScheduleIds[bot.id] = schedule.id
            var status = botStatuses[bot.id] ?? .offline
            status.state = .working
            status.activeScheduleId = schedule.id
            botStatuses[bot.id] = status
        }
    }

    /// 后台投递定时任务触发消息到目标会话（isolated 走独立后台会话，main 走主会话；不创建 DispatchTask，不在对话流中伪造用户气泡）
    private func deliverScheduledTrigger(for schedule: BotSchedule, to bot: Bot, toastOnError: Bool) {
        let message = schedulePromptTracker.triggerMessage(for: schedule, bot: bot)
        let deliveryGeneration = schedulePromptTracker.generation(for: bot.id, sessionMode: schedule.sessionMode)
        let scheduleGen = scheduleDeliveryGenerations[schedule.id, default: 0]
        let dispatcher = dispatcher
        let targetSession = dispatcher.targetSession(for: schedule, of: bot)
        let scheduleId = schedule.id
        let scheduleName = schedule.name
        let terminalName = targetSession.herdrSessionName
        markScheduleActive(schedule, of: bot)

        Task.detached { [weak self] in
            var deliveryError: String?
            do {
                try await dispatcher.deliverDirectMessage(message, to: targetSession)
            } catch {
                deliveryError = error.localizedDescription
            }

            let wasDeactivated = await MainActor.run { [weak self] () -> Bool in
                guard let self else { return true }
                self.firingScheduleIds.remove(scheduleId)
                // 投递期间被用户暂停或删除：丢弃本次结果，若已送达独立会话则顺手中断/停止
                if self.scheduleDeliveryGenerations[scheduleId, default: 0] != scheduleGen {
                    if deliveryError == nil, schedule.sessionMode == .isolated {
                        let hasAnyIsolated = self.schedules.contains {
                            $0.botId == bot.id && $0.sessionMode == .isolated
                        }
                        if hasAnyIsolated {
                            self.interruptOrStopScheduleSession(for: bot)
                        } else {
                            self.stopScheduleSession(of: bot)
                        }
                    }
                    return true
                }
                if let deliveryError {
                    if schedule.sessionMode == .isolated, self.activeIsolatedScheduleIds[bot.id] == scheduleId {
                        self.activeIsolatedScheduleIds.removeValue(forKey: bot.id)
                    } else if schedule.sessionMode == .main, self.activeMainScheduleIds[bot.id] == scheduleId {
                        self.activeMainScheduleIds.removeValue(forKey: bot.id)
                    }
                    _ = try? self.store.updateSchedule(id: scheduleId) { current in
                        current.lastStatus = .failed(message: deliveryError)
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
                    self.schedulePromptTracker.markDelivered(
                        for: schedule,
                        bot: bot,
                        expectedGeneration: deliveryGeneration
                    )
                }
                return false
            }
            if !wasDeactivated {
                await self?.refreshBotStates(terminalName: terminalName)
            }
        }
    }
}
