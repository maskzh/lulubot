import Foundation
import LuluBotClient
import LuluBotCore
import Testing

@MainActor
@Suite("会话列表摘要")
struct ConversationPreviewTests {
    private func bot(_ id: String, name: String, summary: String? = nil) -> Bot {
        var bot = Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)")
        bot.summary = summary
        return bot
    }

    @Test("Bot 摘要：等待处理显示阻塞说明，否则展示最近回复或用户提问")
    func botSubtitle() {
        let mirror = EngineMirror()
        let target = bot("a", name: "A", summary: "简介")
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        var task = DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "旧问题", createdAt: base, status: .completed)
        task.reply = TaskReply(text: "最新回复", createdAt: base.addingTimeInterval(1))
        mirror.apply(.tasks([task]))
        #expect(ConversationPreview.subtitle(for: target, mirror: mirror) == "最新回复")

        // blocked 优先展示阻塞说明
        let blocked = BotRuntimeStatus(state: .blocked, message: "等待批准执行命令")
        #expect(ConversationPreview.subtitle(for: target, status: blocked, mirror: mirror) == "等待批准执行命令")
        let blockedWithoutMessage = BotRuntimeStatus(state: .blocked)
        #expect(
            ConversationPreview.subtitle(for: target, status: blockedWithoutMessage, mirror: mirror)
                == BotRuntimeState.blocked.title
        )

        // 无任务时回退 Bot 简介
        #expect(ConversationPreview.subtitle(for: target, mirror: EngineMirror()) == "简介")
    }

    @Test("群聊摘要：回应中列出成员，否则展示最近成员发言或成员列表")
    func groupSubtitle() {
        let mirror = EngineMirror()
        let a = bot("a", name: "A")
        let b = bot("b", name: "B")
        let group = BotGroup(id: "g", name: "群", memberIds: ["a", "b"])
        mirror.apply(.bots([a, b]))

        // 无任务时展示成员列表
        #expect(ConversationPreview.subtitle(for: group, members: [a, b], busy: [], mirror: mirror) == "A、B")

        // 进行中成员任务触发「正在回应」
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let pending = DispatchTask(
            id: "g1", botId: "b", botName: "B", prompt: "问题", groupId: "g",
            createdAt: base, status: .running
        )
        mirror.apply(.tasks([pending]))
        #expect(ConversationPreview.subtitle(for: group, mirror: mirror) == L("B 正在回应", "B responding"))

        // 完成后展示带发言人的最新回复
        var replied = pending
        replied.status = .completed
        replied.reply = TaskReply(text: "已经处理完成", createdAt: base.addingTimeInterval(1))
        mirror.apply(.tasks([replied]))
        #expect(ConversationPreview.subtitle(for: group, mirror: mirror) == "B：已经处理完成")
    }
}
