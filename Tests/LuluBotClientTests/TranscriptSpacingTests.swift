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
}
