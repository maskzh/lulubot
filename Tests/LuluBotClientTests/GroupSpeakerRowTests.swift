import Foundation
import LuluBotClient
import LuluBotCore
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("群聊成员发言：发言头 + 通栏正文")
struct GroupSpeakerRowTests {
    private func memberTask(_ id: String, bot: String, at seconds: TimeInterval, text: String) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot,
            botName: bot,
            prompt: "",
            groupId: "g1",
            createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = .completed
        task.reply = TaskReply(text: text, createdAt: Date(timeIntervalSince1970: seconds + 0.5))
        return task
    }

    private func speakers(_ rows: [TranscriptDisplayRow]) -> [String] {
        rows.compactMap { if case .groupSpeaker(_, let bot) = $0.kind { bot } else { nil } }
    }

    @Test("成员发言拆成发言头 + 与单聊相同的正文行，不再整条装进气泡")
    func memberReplyUsesFlatRows() throws {
        let model = BotConversationModel(botId: "g1", fileExists: { _ in true }, showsReplyActions: true)
        model.update(tasks: [memberTask("m1", bot: "a", at: 0, text: "群里的回复")])
        let rows = model.displayRows

        #expect(speakers(rows) == ["a"])
        #expect(rows.contains { if case .replyMarkdown("r-m1", _) = $0.kind { true } else { false } })
        // 发言头属于这条回复，紧挨正文
        let header = try #require(rows.firstIndex { if case .groupSpeaker = $0.kind { true } else { false } })
        if case .replyMarkdown = rows[header + 1].kind {} else { Issue.record("发言头后应紧跟正文") }
        // 拷贝 / 引用与单聊一样在正文下方
        #expect(rows.last.map { if case .replyActions("r-m1", _, _, _, nil) = $0.kind { true } else { false } } == true)
        // 通栏正文与单聊一样参与长按菜单
        #expect(rows.first { if case .replyMarkdown = $0.kind { true } else { false } }?.replyMenuId == "r-m1")
    }

    @Test("同一成员连续发言只在第一条显示发言头，换人或中间插入用户消息后重新显示")
    func consecutiveSameSpeakerMerges() {
        var user = DispatchTask(id: "u1", botId: "g1", botName: "群", prompt: "继续", groupId: "g1", createdAt: Date(timeIntervalSince1970: 30))
        user.status = .completed
        let model = BotConversationModel(botId: "g1", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [
            memberTask("m1", bot: "a", at: 0, text: "第一条"),
            memberTask("m2", bot: "a", at: 1, text: "第二条"),
            memberTask("m3", bot: "b", at: 2, text: "换人"),
            user,
            memberTask("m4", bot: "b", at: 40, text: "用户之后"),
        ])
        #expect(speakers(model.displayRows) == ["a", "b", "b"])
    }
}
