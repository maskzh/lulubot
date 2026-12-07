import Foundation
import LuluBotCore
import LuluBotDesign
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

    @Test("后台定时会话胶囊区分阻塞、异常、执行中与空闲")
    func scheduleSessionBadgeStates() {
        let blocked = BotRuntimeStatus(
            state: .blocked,
            blocked: BotBlockedPrompt(kind: .permission, message: "需要确认写文件")
        )
        #expect(ScheduleSessionBadge.make(from: blocked) != nil)
        #expect(ScheduleSessionBadge.detailMessage(from: blocked) == "需要确认写文件")

        let working = BotRuntimeStatus(state: .working, message: "执行巡检脚本")
        #expect(ScheduleSessionBadge.make(from: working) != nil)
        #expect(ScheduleSessionBadge.detailMessage(from: working) == "执行巡检脚本")

        let idle = BotRuntimeStatus(state: .idle)
        #expect(ScheduleSessionBadge.make(from: idle) == nil)
    }
}
