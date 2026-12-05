import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotDesign

@MainActor
@Suite("对话留白：回复操作栏占位只在显示它的平台生效")
struct TranscriptSpacingTests {
    private func completedTask(_ id: String, group: String? = nil, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: "a", botName: "A", prompt: "问题 \(id)", groupId: group,
            inboxDirPath: "/tmp/\(id)", createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = .completed
        task.reply = TaskReply(text: "回复 \(id)", createdAt: Date(timeIntervalSince1970: seconds + 1))
        return task
    }

    private func rows(showsReplyActions: Bool) -> [TranscriptDisplayRow] {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: showsReplyActions)
        model.update(tasks: [completedTask("t1", at: 0), completedTask("t2", at: 10)])
        return model.displayRows
    }

    @Test("不显示操作栏时不生成操作栏行，回复最后一行直接留任务间隔")
    func menuStyleHasNoActionRows() throws {
        let result = rows(showsReplyActions: false)
        #expect(!result.contains { if case .replyActions = $0.kind { true } else { false } })
        // 第二条用户消息之前的一行，就是上一条回复的最后一行
        let secondUserIndex = try #require(result.lastIndex { if case .userMessage = $0.kind { true } else { false } })
        let previous = result[result[..<secondUserIndex].lastIndex { if case .timeSeparator = $0.kind { false } else { true } }!]
        #expect(previous.kind.replyId != nil)
        #expect(previous.bottomPadding == DS.Spacing.section)
    }

    @Test("显示操作栏时正文与操作栏之间留小间距，操作栏后留任务间隔")
    func inlineStyleKeepsActionRows() throws {
        let result = rows(showsReplyActions: true)
        let actionIndex = try #require(result.lastIndex { if case .replyActions = $0.kind { true } else { false } })
        #expect(result[actionIndex - 1].bottomPadding == DS.Spacing.md)
    }

    @Test("回复原文可按回复 ID 查到（iOS 长按菜单用），不依赖操作栏行")
    func replySourcesWithoutActionRows() {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [completedTask("t1", at: 0)])
        #expect(model.replySources.values.map(\.text) == ["回复 t1"])
        #expect(model.replySources.values.map(\.taskId) == ["t1"])
    }

    @Test("卡片回调（系统事件）不在对话流里显示成系统消息，交互反馈由卡片自身给出")
    func surfaceCallbackHasNoSystemRow() {
        var callback = DispatchTask(
            id: "cb", botId: "a", botName: "A", prompt: "\(DispatchTask.surfaceCallbackPromptPrefix)surface_id=s1] …",
            displayPrompt: "卡片操作：发布单 · deploy", inboxDirPath: "/tmp/cb", createdAt: Date(timeIntervalSince1970: 20), isSystemEvent: true
        )
        callback.status = .completed
        callback.reply = TaskReply(text: "已处理", createdAt: Date(timeIntervalSince1970: 21))
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [completedTask("t1", at: 0), callback])
        #expect(!model.displayRows.contains { $0.id == "u-cb" })
        #expect(model.displayRows.contains { $0.kind.replyId == "r-cb" })
    }

    @Test("已写入回复、只等本轮收尾的任务不再显示思考态")
    func repliedRunningTaskIsNotThinking() {
        var task = completedTask("t1", at: 0)
        task.status = .running
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [task])
        #expect(model.pendingStartDate == nil)
        #expect(model.pendingCount == 0)
    }

    @Test("挂在回复下的卡片算作该回复的一部分，收到回复时一起参与滚动定位")
    func replyCardFollowsReplyScroll() {
        var task = completedTask("t1", at: 0)
        task.reply?.surfaceIds = ["s1"]
        let card = BotSurface(id: "s1", botId: "a", taskId: "t1", mode: .interactive, status: .active, title: "卡片", components: [])
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [task])
        model.update(surfaces: [card])
        let cardRow = model.displayRows.first { $0.id == "surface-s1" }
        #expect(cardRow?.scrollReplyId == "r-t1")
        #expect(cardRow?.kind.replyId == nil)
    }
}
