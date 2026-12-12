import Foundation
import Testing
@testable import LuluBotCore

@Suite("主会话空闲回收判定")
struct IdleReclaimTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func status(_ state: BotRuntimeState, idleFor seconds: TimeInterval?) -> BotRuntimeStatus {
        BotRuntimeStatus(state: state, statusSince: seconds.map { now.addingTimeInterval(-$0) })
    }

    private func check(
        _ status: BotRuntimeStatus,
        pending: Bool = false,
        subagents: Bool = false,
        autoConfirming: Bool = false,
        nextSchedule: Date? = nil
    ) -> Bool {
        IdleReclaim.shouldReclaim(
            status: status,
            now: now,
            hasPendingTasks: pending,
            hasLiveSubagents: subagents,
            isAutoConfirming: autoConfirming,
            nextMainScheduleAt: nextSchedule
        )
    }

    @Test("空闲满时限才回收，没满或不知道空闲多久不回收")
    func idleThreshold() {
        #expect(check(status(.idle, idleFor: IdleReclaim.idleSeconds)))
        #expect(!check(status(.idle, idleFor: IdleReclaim.idleSeconds - 1)))
        #expect(!check(status(.idle, idleFor: nil)))
    }

    @Test("工作中、等待用户、不上报状态、已离线都不回收")
    func nonIdleStates() {
        for state in [BotRuntimeState.working, .blocked, .running, .offline] {
            #expect(!check(status(state, idleFor: IdleReclaim.idleSeconds * 2)))
        }
    }

    @Test("有进行中任务、子代理、代为确认启动提示时不回收")
    func busyConditions() {
        let idle = status(.idle, idleFor: IdleReclaim.idleSeconds * 2)
        #expect(!check(idle, pending: true))
        #expect(!check(idle, subagents: true))
        #expect(!check(idle, autoConfirming: true))
    }

    @Test("主会话定时任务正在执行或时限内即将触发时不回收，更晚触发的不影响")
    func schedules() {
        var active = status(.idle, idleFor: IdleReclaim.idleSeconds * 2)
        active.activeScheduleId = "s1"
        #expect(!check(active))
        let idle = status(.idle, idleFor: IdleReclaim.idleSeconds * 2)
        #expect(!check(idle, nextSchedule: now.addingTimeInterval(IdleReclaim.idleSeconds - 1)))
        #expect(check(idle, nextSchedule: now.addingTimeInterval(IdleReclaim.idleSeconds)))
    }
}
