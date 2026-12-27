import Foundation
import Testing
@testable import LuluBotCore

@Suite("系统后台话题判定")
struct ThreadSystemBackgroundTests {
    @Test("schedule 与非项目 dispatch 为系统后台话题，项目内 dispatch 与用户话题可见")
    func isSystemBackground() {
        let schedule = BotThread(id: "t-sched", botId: "a", title: "定时", kind: .schedule)
        let privateDispatch = BotThread(id: "t-dispatch", botId: "a", title: "派单", kind: .dispatch)
        let emptyProjectDispatch = BotThread(id: "t-dispatch-empty", botId: "a", projectId: " ", title: "派单", kind: .dispatch)
        let projectDispatch = BotThread(id: "t-project-dispatch", botId: "a", projectId: "p1", title: "项目派单", kind: .dispatch)
        let projectSchedule = BotThread(id: "t-project-sched", botId: "a", projectId: "p1", title: "项目定时", kind: .schedule)
        let user = BotThread(id: "t-user", botId: "a", title: "用户", kind: .user)
        let def = BotThread(id: "a", botId: "a", title: "默认", kind: .default)

        #expect(schedule.isSystemBackground)
        #expect(privateDispatch.isSystemBackground)
        #expect(emptyProjectDispatch.isSystemBackground)
        #expect(projectSchedule.isSystemBackground)
        #expect(!projectDispatch.isSystemBackground)
        #expect(!user.isSystemBackground)
        #expect(!def.isSystemBackground)
    }

    @Test("BotSchedule 兼容解码可选 deliveryThreadId")
    func scheduleDecodesDeliveryThreadId() throws {
        let json = """
        {"id":"sched-a","botId":"a","name":"早报","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"汇总","deliveryThreadId":"thread-1"}
        """
        let decoded = try JSONDecoder().decode(BotSchedule.self, from: Data(json.utf8))
        #expect(decoded.deliveryThreadId == "thread-1")

        let legacyJSON = """
        {"id":"sched-b","botId":"a","name":"早报","kind":{"type":"cron","expression":"0 9 * * *"},"prompt":"汇总"}
        """
        let legacy = try JSONDecoder().decode(BotSchedule.self, from: Data(legacyJSON.utf8))
        #expect(legacy.deliveryThreadId == nil)
    }
}
