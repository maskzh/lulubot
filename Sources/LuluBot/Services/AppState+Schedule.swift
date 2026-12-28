import Foundation
import LuluBotClient
import LuluBotCore

// MARK: - 原生托管定时任务调度与管理

extension AppState {
    /// 查询指定连接上 Bot 的全部定时任务
    func schedules(for bot: Bot, on connection: MacConnection? = nil) -> [BotSchedule] {
        (connection ?? localConnection).session.mirror.schedules(for: bot)
    }

    /// 指定 Bot 当前已启用的定时任务数（驱动顶栏角标，逻辑与 iOS 共用）
    func enabledScheduleCount(for bot: Bot, on connection: MacConnection? = nil) -> Int {
        (connection ?? localConnection).session.mirror.enabledScheduleCount(for: bot)
    }

    /// 独立定时任务后台会话在线时的运行态
    func onlineScheduleSessionStatus(for schedule: BotSchedule, on connection: MacConnection? = nil) -> BotRuntimeStatus? {
        (connection ?? localConnection).session.mirror.onlineScheduleSessionStatus(for: schedule)
    }

    /// 解析指定定时任务当前应展示在行尾的运行态（Mac 与 iOS 共用）
    func activeScheduleStatus(for schedule: BotSchedule, of bot: Bot, on connection: MacConnection? = nil) -> BotRuntimeStatus? {
        (connection ?? localConnection).session.mirror.activeRuntimeStatus(for: schedule, of: bot)
    }

    /// 聚合判断该 Bot 的定时任务或 `-sched` 会话是否存在需要感知的异常（逻辑与 iOS 共用）
    func scheduleAlertLevel(for bot: Bot, on connection: MacConnection? = nil) -> ScheduleAlertLevel? {
        (connection ?? localConnection).session.mirror.scheduleAlertLevel(for: bot)
    }

    /// 顶栏会话标题 Tooltip 中展示的定时任务异常补充提示（逻辑与 iOS 共用）
    func scheduleAlertSummary(for bot: Bot, on connection: MacConnection? = nil) -> String? {
        (connection ?? localConnection).session.mirror.scheduleAlertSummary(for: bot)
    }

    /// 在系统终端中 attach 到该定时任务关联话题的终端（用于排查 blocked / error）
    func openScheduleSessionInTerminal(for schedule: BotSchedule, of bot: Bot, connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        guard ensureLocalSession(for: target) else { return }
        guard let sessionName = scheduleTerminalName(for: schedule, on: target) else {
            target.session.toast = L("会话尚未启动", "Session not started")
            return
        }
        let title = L(
            "\(L10n.appName) · \(bot.name) · \(schedule.name)（关闭窗口不中断后台）",
            "\(L10n.appName) · \(bot.name) · \(schedule.name) (Closing keeps background running)"
        )
        captureService.openTerminal(running: runtime.attachShellCommand(forTerminal: sessionName), title: title)
    }

    func runScheduleNow(_ schedule: BotSchedule, on connection: MacConnection? = nil) {
        (connection ?? localConnection).session.runScheduleNow(schedule)
    }

    func toggleScheduleEnabled(_ schedule: BotSchedule, on connection: MacConnection? = nil) {
        (connection ?? localConnection).session.toggleScheduleEnabled(schedule)
    }

    func deleteSchedule(_ schedule: BotSchedule, on connection: MacConnection? = nil) {
        (connection ?? localConnection).session.deleteSchedule(schedule)
    }
}
