import Foundation
import LuluBotCore

// MARK: - 原生托管定时任务调度与管理

/// 定时任务与后台定时会话的聚合告警级别（用于顶栏胶囊警示着色）
enum ScheduleAlertLevel: Equatable {
    /// 存在失败的定时任务或后台定时会话等待确认
    case warning
    /// 后台定时会话上报异常错误
    case error
}

extension AppState {
    /// 查询指定 Bot 的全部定时任务
    func schedules(for bot: Bot) -> [BotSchedule] {
        schedules.filter { $0.botId == bot.id }
    }

    /// 指定 Bot 当前已启用的定时任务数（驱动头像与顶栏角标）
    func enabledScheduleCount(for bot: Bot) -> Int {
        schedules.reduce(0) { count, item in
            count + (item.botId == bot.id && item.enabled ? 1 : 0)
        }
    }

    /// 指定 Bot 定时任务独立后台会话（`-sched`）的当前运行态
    func scheduleSessionStatus(of bot: Bot) -> BotRuntimeStatus? {
        scheduleSessionStatuses[bot.id]
    }

    /// 聚合判断该 Bot 的定时任务或 `-sched` 会话是否存在需要感知的异常
    func scheduleAlertLevel(for bot: Bot) -> ScheduleAlertLevel? {
        let sessionStatus = scheduleSessionStatuses[bot.id]
        if ScheduleAlertTracker.normalizedErrorMessage(from: sessionStatus) != nil {
            return .error
        }
        if sessionStatus?.state == .blocked {
            return .warning
        }
        let hasFailedSchedule = schedules.contains { item in
            guard item.botId == bot.id else { return false }
            if case .failed = item.lastStatus { return true }
            return false
        }
        return hasFailedSchedule ? .warning : nil
    }

    /// 顶栏胶囊 Tooltip 中展示的定时任务异常补充提示
    func scheduleAlertSummary(for bot: Bot) -> String? {
        var parts: [String] = []
        let sessionStatus = scheduleSessionStatuses[bot.id]
        if sessionStatus?.state == .blocked {
            parts.append(L("后台定时会话等待确认", "Schedule session needs input"))
        } else if ScheduleAlertTracker.normalizedErrorMessage(from: sessionStatus) != nil {
            parts.append(L("后台定时会话异常", "Schedule session error"))
        }
        let failedCount = schedules.reduce(0) { count, item in
            guard item.botId == bot.id, case .failed = item.lastStatus else { return count }
            return count + 1
        }
        if failedCount > 0 {
            parts.append(L("\(failedCount) 个定时任务触发失败", "\(failedCount) scheduled task(s) failed"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 在系统终端中 attach 到该 Bot 的 `-sched` 后台定时会话（用于排查 blocked / error）
    func openScheduleSessionInTerminal(for bot: Bot) {
        let sessionName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        let title = L(
            "\(L10n.appName) · \(bot.name) 定时会话（关闭窗口不中断后台）",
            "\(L10n.appName) · \(bot.name) Schedule Session (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: sessionName), title: title)
    }

    func runScheduleNow(_ schedule: BotSchedule) { engine.runScheduleNow(schedule) }
    func toggleScheduleEnabled(_ schedule: BotSchedule) { engine.toggleScheduleEnabled(schedule) }
    func deleteSchedule(_ schedule: BotSchedule) { engine.deleteSchedule(schedule) }
}
