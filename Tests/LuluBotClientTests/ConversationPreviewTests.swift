import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit
import Testing

@MainActor
@Suite("会话列表摘要")
struct ConversationPreviewTests {
    private func bot(_ id: String, name: String, summary: String? = nil) -> Bot {
        var bot = Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)")
        bot.summary = summary
        return bot
    }

    private func makeThread(_ id: String, bot: String, kind: ThreadKind = .user, title: String? = nil) -> BotThread {
        BotThread(id: id, botId: bot, title: title ?? id, kind: kind)
    }

    @Test("Bot 默认话题摘要：等待处理显示阻塞说明，否则展示最近回复或用户提问")
    func botSubtitle() {
        let mirror = EngineMirror()
        let target = bot("a", name: "A", summary: "简介")
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let def = makeThread("a", bot: "a", kind: .default, title: "A")
        mirror.apply(.bots([target]))
        mirror.apply(.threads(ThreadDelta(upserted: [def], removedIds: [])))

        var task = DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "旧问题", threadId: "a", createdAt: base, status: .completed)
        task.reply = TaskReply(text: "最新回复", createdAt: base.addingTimeInterval(1))
        mirror.apply(.tasks([task]))
        #expect(ConversationPreview.subtitle(for: target, mirror: mirror) == "最新回复")

        // blocked 优先展示阻塞说明
        mirror.apply(.threadStatuses(["a": BotRuntimeStatus(state: .blocked, message: "等待批准执行命令")]))
        #expect(ConversationPreview.subtitle(for: target, mirror: mirror) == "等待批准执行命令")
        mirror.apply(.threadStatuses(["a": BotRuntimeStatus(state: .blocked)]))
        #expect(ConversationPreview.subtitle(for: target, mirror: mirror) == BotRuntimeState.blocked.title)

        // 无任务时回退 Bot 简介
        #expect(ConversationPreview.subtitle(for: target, mirror: EngineMirror()) == "简介")
    }

    @Test("多话题摘要隔离：非默认话题展示自己的最近回复，空话题回退话题标题")
    func topicSubtitleIsolation() {
        let mirror = EngineMirror()
        let a = bot("a", name: "A", summary: "简介")
        let def = makeThread("a", bot: "a", kind: .default, title: "A")
        let other = makeThread("a-2", bot: "a", title: "调研话题")
        mirror.apply(.bots([a]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, other], removedIds: [])))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "话题问题", threadId: "a-2", createdAt: base, status: .completed)
        task.reply = TaskReply(text: "话题回复", createdAt: base.addingTimeInterval(1))
        mirror.apply(.tasks([task]))

        let defaultTarget = ChatTarget(bot: a, thread: def)
        let otherTarget = ChatTarget(bot: a, thread: other)
        #expect(ConversationPreview.subtitle(for: defaultTarget, mirror: mirror) == "简介")
        #expect(ConversationPreview.subtitle(for: otherTarget, mirror: mirror) == "话题回复")
        let emptyTopic = makeThread("a-3", bot: "a", title: "空话题")
        mirror.apply(.threads(ThreadDelta(upserted: [emptyTopic], removedIds: [])))
        #expect(ConversationPreview.subtitle(for: ChatTarget(bot: a, thread: emptyTopic), mirror: mirror) == "空话题")
    }
}
