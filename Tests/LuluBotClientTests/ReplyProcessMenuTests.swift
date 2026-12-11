import Foundation
import LuluBotClient
import LuluBotCore
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("回复过程入口与长按菜单数据")
struct ReplyProcessMenuTests {
    private func task(
        _ id: String,
        at seconds: TimeInterval,
        prompt: String? = nil,
        text: String? = nil,
        steps: [TaskStep] = [],
        postReplies: [TaskReply] = [],
        groupId: String? = nil
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: groupId == nil ? "a" : id,
            botName: "A",
            prompt: prompt ?? "问题 \(id)",
            groupId: groupId,
            inboxDirPath: "/tmp/\(id)",
            createdAt: Date(timeIntervalSince1970: seconds),
            steps: steps
        )
        task.status = .completed
        if let text {
            task.reply = TaskReply(text: text, createdAt: Date(timeIntervalSince1970: seconds + 0.5))
        }
        task.postReplies = postReplies
        return task
    }

    @Test("有过程步骤的回复：对话里不再生成过程行，Mac 悬停操作栏带上同一份过程数据")
    func processMovesToActionBar() throws {
        let steps = [TaskStep(text: "读取文件", createdAt: Date(timeIntervalSince1970: 0.1))]
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: true)
        model.update(tasks: [task("t1", at: 0, text: "回复内容", steps: steps)])

        #expect(!model.displayRows.contains { if case .replyHeader = $0.kind { true } else { false } })
        let actionRow = try #require(model.displayRows.first { if case .replyActions = $0.kind { true } else { false } })
        guard case .replyActions(_, _, _, _, let process, _) = actionRow.kind else {
            Issue.record("不是操作栏行")
            return
        }
        #expect(process?.steps == steps)
        #expect(process?.steps.count == 1)
    }

    @Test("没有过程步骤的回复：操作栏不带过程，iOS 菜单也不显示查看过程")
    func replyWithoutStepsHasNoProcess() throws {
        let macModel = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: true)
        macModel.update(tasks: [task("t1", at: 0, text: "回复内容")])
        let actionRow = try #require(macModel.displayRows.first { if case .replyActions = $0.kind { true } else { false } })
        guard case .replyActions(_, _, _, _, let process, _) = actionRow.kind else {
            Issue.record("不是操作栏行")
            return
        }
        #expect(process == nil)

        let iosModel = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        iosModel.update(tasks: [task("t1", at: 0, text: "回复内容")])
        #expect(iosModel.replyMenuSources["r-t1"]?.showsProcess == false)
    }

    @Test("回复顶部只有引用时保留引用行；只有过程时不留空白占位")
    func headerOnlyExistsForQuote() throws {
        // 任务 1 的回复被任务 2 的用户消息隔开，才会生成引用行
        let first = task("t1", at: 0, prompt: "第一条问题", text: "第一条回复", steps: [TaskStep(text: "读文件")])
        var second = task("t2", at: 0.25, text: nil)
        second.reply = nil
        second.status = .running

        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [first, second])

        let header = try #require(model.displayRows.first { if case .replyHeader = $0.kind { true } else { false } })
        guard case .replyHeader(_, _, let quote) = header.kind else {
            Issue.record("不是引用行")
            return
        }
        #expect(quote == "第一条问题")
    }

    @Test("按回复归组汇总长按菜单：正文、过程、引用各自按可用性显示")
    func menuSourcesAggregateByReply() throws {
        let steps = [TaskStep(text: "读取文件"), TaskStep(text: "运行命令")]
        let reply = task("t1", at: 0, text: "整条回复原文", steps: steps)
        var postTask = task("t2", at: 10, text: nil)
        postTask.postReplies = [TaskReply(text: "补发的过程说明")]

        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [reply, postTask])

        let source = try #require(model.replyMenuSources["r-t1"])
        #expect(source.text == "整条回复原文")
        #expect(source.showsCopy)
        #expect(source.showsQuote)
        #expect(source.showsSelectText)
        #expect(source.showsProcess)
        #expect(source.process?.steps.count == 2)

        // 同一条回复的所有行共享同一个 quoteGroupId，菜单拿到同一份数据
        let replyRows = model.displayRows.filter { $0.quoteGroupId == "r-t1" }
        #expect(!replyRows.isEmpty)
        #expect(replyRows.allSatisfy { $0.contextMenuReplyId == "r-t1" })

        let post = try #require(model.replyMenuSources["p-t2-0"])
        #expect(post.text == "补发的过程说明")
        #expect(post.showsCopy)
        #expect(post.showsQuote == false)
        #expect(post.showsProcess == false)
    }

    @Test("群聊成员的发言不提供查看过程，但正文仍可拷贝")
    func groupReplyHasNoProcess() throws {
        let groupTask = task("m1", at: 0, prompt: "", text: "群里的回复", steps: [TaskStep(text: "读文件")], groupId: "g1")
        let model = BotConversationModel(botId: "g1", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [groupTask])

        let source = try #require(model.replyMenuSources["r-m1"])
        #expect(source.showsCopy)
        #expect(source.process == nil)
        // 群聊气泡不参与列表长按菜单，避免抢走成员发言原本的交互
        let row = try #require(model.displayRows.first { $0.kind.replyId == "r-m1" })
        #expect(row.contextMenuReplyId == nil)
    }

    @Test("只有过程没有正文的回复：菜单只显示查看过程")
    func emptyTextWithStepsOnlyShowsProcess() throws {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [task("t1", at: 0, text: "", steps: [TaskStep(text: "读文件")])])

        let source = try #require(model.replyMenuSources["r-t1"])
        #expect(source.showsCopy == false)
        #expect(source.showsQuote == false)
        #expect(source.showsSelectText == false)
        #expect(source.showsProcess)
    }
}
