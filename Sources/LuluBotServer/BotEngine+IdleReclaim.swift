import Foundation
import LuluBotCore

// MARK: - 单聊主会话与独立定时任务会话的空闲回收

extension BotEngine {
    /// 到了检查间隔就回收空闲满时限的单聊主会话与独立定时任务会话（由定时任务循环驱动）
    func reclaimIdleSessionsIfDue(now: Date = Date()) {
        if let last = lastIdleReclaimCheckAt, now.timeIntervalSince(last) < IdleReclaim.checkIntervalSeconds { return }
        lastIdleReclaimCheckAt = now
        reclaimIdleSessions(now: now)
    }

    /// 结束空闲满时限的单聊主会话终端：只停进程，不动会话 id 与 hasConversation，下次投递时按会话 id 恢复。
    /// 群会话不在这里回收；独立定时任务会话见 `reclaimIdleScheduleSessions`
    func reclaimIdleSessions(now: Date = Date()) {
        guard hasLoadedInitialRuntimeStates else { return }
        reclaimIdleScheduleSessions(now: now)
        for bot in bots {
            guard let status = botStatuses[bot.id], canReclaimMainSession(of: bot, status: status, now: now),
                  reclaimingBotIds.insert(bot.id).inserted else { continue }
            let runtime = runtime
            let since = status.statusSince
            Task.detached { [weak self] in
                // 动手前再确认一次：仍空闲且状态没变过，期间也没有新任务
                let latest = await runtime.queryStatus(for: bot)
                let stillIdle = latest.state == .idle && latest.statusSince == since
                if stillIdle, await self?.hasPendingMainTask(botId: bot.id) == false {
                    runtime.stop(bot: bot)
                }
                await self?.finishReclaim(bot)
            }
        }
    }

    private func canReclaimMainSession(of bot: Bot, status: BotRuntimeStatus, now: Date) -> Bool {
        let nextMainSchedule = schedules
            .filter { $0.botId == bot.id && $0.enabled && $0.sessionMode == .main }
            .compactMap(\.nextFireAt)
            .min()
        return IdleReclaim.shouldReclaim(
            status: status,
            now: now,
            hasPendingTasks: hasPendingMainTask(botId: bot.id),
            hasLiveSubagents: subagentsByBot[bot.id]?.isEmpty == false,
            isAutoConfirming: runtime.isAutoConfirming(bot.herdrSessionName),
            nextScheduleAt: nextMainSchedule
        )
    }

    /// 结束空闲满时限、且下次触发也在时限之后的独立定时任务会话：保留会话记录，下次触发按会话 id 恢复
    private func reclaimIdleScheduleSessions(now: Date) {
        for (schedule, bot, session) in isolatedScheduleSessions() {
            guard let status = scheduleSessionStatuses[schedule.id],
                  IdleReclaim.shouldReclaim(
                      status: status,
                      now: now,
                      hasPendingTasks: false,
                      hasLiveSubagents: false,
                      isAutoConfirming: runtime.isAutoConfirming(session.herdrSessionName),
                      nextScheduleAt: schedule.nextFireAt
                  ) else { continue }
            stopScheduleSession(for: schedule, of: bot, forgetConversation: false)
        }
    }

    private func hasPendingMainTask(botId: String) -> Bool {
        tasks.contains { $0.botId == botId && $0.groupId == nil && $0.status.isPending }
    }

    private func finishReclaim(_ bot: Bot) async {
        reclaimingBotIds.remove(bot.id)
        await refreshBotStates(terminalName: bot.herdrSessionName)
    }
}
