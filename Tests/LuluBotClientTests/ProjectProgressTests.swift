import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("Project Progress 卡片摘要、续聊目标与未读")
struct ProjectProgressTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String, name: String? = nil, projectId: String? = nil, isLead: Bool = false) -> Bot {
        Bot(id: id, name: name ?? id, agentId: "codex", workspacePath: "/tmp/\(id)", createdAt: baseDate, isLead: isLead, projectId: projectId)
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String? = nil,
        kind: ThreadKind = .user,
        lastActiveAt seconds: TimeInterval = 0
    ) -> BotThread {
        BotThread(id: id, botId: botId, projectId: projectId, title: id, kind: kind, lastActiveAt: baseDate.addingTimeInterval(seconds))
    }

    private func task(_ id: String, bot: String, thread: String, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.status = .completed
        task.reply = TaskReply(text: "reply", createdAt: baseDate.addingTimeInterval(seconds + 1))
        return task
    }

    @Test("BoardCard 容错解码 note 与 RFC3339 updatedAt")
    func decodesNoteAndUpdatedAt() throws {
        let json = Data(#"""
        {"projectId":"prj-1","cards":[
          {"id":"c-1","rev":2,"title":"卡片","status":"done","ownerBotId":"lead",
           "result":"已完成结果","note":"旧说明","updatedAt":"2026-12-26T09:30:00.500Z","artifacts":[]},
          {"id":"c-2","rev":1,"title":"无派生字段","status":"todo","ownerBotId":"lead"}
        ]}
        """#.utf8)
        let board = try EngineProtocol.decode(ProjectBoardSummary.self, from: json)
        #expect(board.cards.count == 2)
        #expect(board.cards[0].note == "旧说明")
        #expect(board.cards[0].updatedAt == RFC3339DateCodec.parse("2026-12-26T09:30:00.500Z"))
        #expect(board.cards[1].note == nil)
        #expect(board.cards[1].updatedAt == nil)
    }

    @Test("displaySummary 单一摘要规则：完成优先 result 回退 note，其余取 note 并过滤空白与重复标题")
    func displaySummaryRules() {
        let doneWithResult = BoardCard(
            id: "c-1", title: "标题", status: .done, ownerBotId: "lead",
            result: "  完成结果  ", note: "说明"
        )
        #expect(doneWithResult.displaySummary == "完成结果")

        let doneFallbackNote = BoardCard(
            id: "c-2", title: "标题", status: .done, ownerBotId: "lead",
            result: "  \n ", note: "  说明  "
        )
        #expect(doneFallbackNote.displaySummary == "说明")

        let doingWithResultOnly = BoardCard(
            id: "c-3", title: "标题", status: .doing, ownerBotId: "lead", result: "不应展示"
        )
        #expect(doingWithResultOnly.displaySummary == nil)

        let todoWithNote = BoardCard(
            id: "c-4", title: "标题", status: .todo, ownerBotId: "lead", note: "进展说明"
        )
        #expect(todoWithNote.displaySummary == "进展说明")

        let blankNote = BoardCard(id: "c-5", title: "标题", status: .blocked, ownerBotId: "lead", note: "   ")
        #expect(blankNote.displaySummary == nil)

        let sameAsTitle = BoardCard(id: "c-6", title: "写文档", status: .doing, ownerBotId: "lead", note: "  写文档  ")
        #expect(sameAsTitle.displaySummary == nil)
    }
}
