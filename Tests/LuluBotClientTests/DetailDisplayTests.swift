import Foundation
import LuluBotCore
import LuluBotDesign
import SwiftUI
import Testing

@Suite("定时任务展示文案")
struct DetailDisplayTests {
    @Test("定时任务副标题保持单行，完整详情保留执行次数与失败原因")
    func scheduleSubtitleAndDetail() {
        let ran = BotSchedule(
            id: "sched-ran",
            botId: "bot-1",
            name: "巡检",
            kind: .cron(expression: "0 * * * *"),
            prompt: "巡检",
            lastFiredAt: Date(),
            lastStatus: .failed(message: "网络超时"),
            fireCount: 2,
            maxRuns: 5
        )
        #expect(!ran.statusSubtitle.contains("\n"))
        #expect(ran.statusDetail.contains("2/5"))
        #expect(ran.statusDetail.contains("网络超时"))
    }

    @Test("后台定时会话胶囊区分阻塞、异常、执行中与空闲，状态色统一走 DS.StatusColor")
    func scheduleSessionBadgeStates() {
        let blocked = BotRuntimeStatus(
            state: .blocked,
            blocked: BotBlockedPrompt(kind: .permission, message: "需要确认写文件")
        )
        let blockedBadge = ScheduleSessionBadge.make(from: blocked)
        #expect(blockedBadge != nil)
        #expect(blockedBadge?.dotColor == DS.StatusColor.blocked)
        #expect(blockedBadge?.textColor == DS.StatusColor.blocked)
        #expect(ScheduleSessionBadge.detailMessage(from: blocked) == "需要确认写文件")

        let failed = BotRuntimeStatus(state: .idle, errorMessage: "执行失败")
        let failedBadge = ScheduleSessionBadge.make(from: failed)
        #expect(failedBadge?.dotColor == DS.StatusColor.error)
        #expect(failedBadge?.textColor == DS.StatusColor.error)

        let working = BotRuntimeStatus(state: .working, message: "执行巡检脚本")
        let workingBadge = ScheduleSessionBadge.make(from: working)
        #expect(workingBadge != nil)
        #expect(workingBadge?.dotColor == DS.StatusColor.working)
        #expect(workingBadge?.textColor == DS.StatusColor.working)
        #expect(ScheduleSessionBadge.detailMessage(from: working) == "执行巡检脚本")

        let idle = BotRuntimeStatus(state: .idle)
        #expect(ScheduleSessionBadge.make(from: idle) == nil)
    }

    @Test("BotRuntimeState 圆点颜色统一走 DS.StatusColor，工作中用品牌色表示「正在推进」")
    func runtimeStateUsesStatusColors() {
        #expect(BotRuntimeState.working.color == DS.StatusColor.working)
        #expect(BotRuntimeState.running.color == DS.StatusColor.working)
        #expect(BotRuntimeState.blocked.color == DS.StatusColor.blocked)
        #expect(BotRuntimeState.idle.color == DS.StatusColor.idle)
        #expect(BotRuntimeState.offline.color == DS.StatusColor.offline)
        #expect(DS.StatusColor.working == BrandTheme.accent)
    }

    @Test("共享 RoleBadge：项目负责人 / 成员文案与身份档位")
    func roleBadgeTitlesAndKinds() {
        #expect(RoleBadge.projectTitle(for: .lead) == L("负责人", "Lead"))
        #expect(RoleBadge.projectTitle(for: .projectRole) == L("成员", "Member"))
        #expect(RoleBadge.projectTitle(for: .invited) == L("成员", "Member"))
        #expect(RoleBadge.Kind.lead != RoleBadge.Kind.member)
    }
}
