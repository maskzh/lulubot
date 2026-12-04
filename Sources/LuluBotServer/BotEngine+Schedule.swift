import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - 原生托管定时任务调度与管理

extension BotEngine {
    /// 定时任务到期检查周期（秒）：同时兜底同步 schedules.json 的外部变更
    private static let scheduleCheckIntervalSeconds: Double = 5

    func reloadSchedulesFromStore() {
        let next = store.loadSchedules()
        if schedules != next { schedules = next }
    }

    /// 启动轻量调度循环：定期检查到期任务并同步外部进程写入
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
            }
        }
    }

    /// 扫描并触发所有已到期定时任务（触发前先推进状态并落盘，避免重复触发）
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

            firingScheduleIds.insert(item.id)
            // 先推进状态并持久化，确保即便投递期间发生下一次 tick 或重启也不会重复触发
            let updated = try? store.updateSchedule(id: item.id) { current in
                current.advanceOnFire(at: now)
            }
            reloadSchedulesFromStore()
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
        toast(L("已触发定时任务「\(schedule.name)」", "Triggered scheduled task \"\(schedule.name)\""))
        deliverScheduledTrigger(for: updated ?? schedule, to: bot, toastOnError: true)
    }

    /// 切换定时任务的启用 / 暂停状态
    public func toggleScheduleEnabled(_ schedule: BotSchedule) {
        let targetEnabled = !schedule.enabled
        let now = Date()
        let nextFireAt: Date?
        if !targetEnabled {
            nextFireAt = nil
        } else {
            switch schedule.kind {
            case .cron(let expr):
                guard let parsed = try? CronExpression(expr),
                      let next = parsed.nextFireDate(after: now) else {
                    toast(L("Cron 表达式无效，无法启用", "Invalid cron expression"))
                    return
                }
                nextFireAt = next
            case .once(let fireAt):
                guard fireAt > now else {
                    toast(L("一次性任务时间已过，无法重新启用", "One-time schedule is in the past"))
                    return
                }
                nextFireAt = fireAt
            }
        }

        _ = try? store.updateSchedule(id: schedule.id) { current in
            current.enabled = targetEnabled
            current.nextFireAt = nextFireAt
        }
        reloadSchedulesFromStore()
    }

    public func deleteSchedule(_ schedule: BotSchedule) {
        schedulePromptTracker.remove(scheduleId: schedule.id, botId: schedule.botId)
        scheduleAlertTracker.remove(scheduleId: schedule.id)
        _ = try? store.deleteSchedule(id: schedule.id)
        reloadSchedulesFromStore()
    }

    /// 停掉 Bot 的定时任务独立后台会话并清除记下的会话 id（删 Bot、切换 Agent 时调用）
    func stopScheduleSession(of bot: Bot) {
        let session = bot.scheduleSession(hasConversation: false)
        let name = session.herdrSessionName
        scheduleSessionStatuses.removeValue(forKey: bot.id)
        try? store.removeAgentSessions { $0 == name }
        let runtime = runtime
        Task.detached {
            runtime.stop(bot: session)
        }
    }

    /// 后台投递定时任务触发消息到目标会话（isolated 走独立后台会话，main 走主会话；不创建 DispatchTask，不在对话流中伪造用户气泡）
    private func deliverScheduledTrigger(for schedule: BotSchedule, to bot: Bot, toastOnError: Bool) {
        let message = schedulePromptTracker.triggerMessage(for: schedule, bot: bot)
        let deliveryGeneration = schedulePromptTracker.generation(for: bot.id, sessionMode: schedule.sessionMode)
        let dispatcher = dispatcher
        let targetSession = dispatcher.targetSession(for: schedule, of: bot)
        let scheduleId = schedule.id
        let scheduleName = schedule.name
        let terminalName = targetSession.herdrSessionName

        Task.detached { [weak self] in
            var deliveryError: String?
            do {
                try await dispatcher.deliverDirectMessage(message, to: targetSession)
            } catch {
                deliveryError = error.localizedDescription
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.firingScheduleIds.remove(scheduleId)
                if let deliveryError {
                    _ = try? self.store.updateSchedule(id: scheduleId) { current in
                        current.lastStatus = .failed(message: deliveryError)
                    }
                    self.reloadSchedulesFromStore()
                    if toastOnError {
                        self.toast(L(
                            "触发定时任务「\(scheduleName)」失败：\(deliveryError)",
                            "Failed to trigger \"\(scheduleName)\": \(deliveryError)"
                        ))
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
            }
            await self?.refreshBotStates(terminalName: terminalName)
        }
    }
}
