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
    func threadSubtitleIsolation() {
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
        let emptyThread = makeThread("a-3", bot: "a", title: "空话题")
        mirror.apply(.threads(ThreadDelta(upserted: [emptyThread], removedIds: [])))
        #expect(ConversationPreview.subtitle(for: ChatTarget(bot: a, thread: emptyThread), mirror: mirror) == "空话题")
    }

    @Test("单聊话题下运行中 / 阻塞子代理参与列表摘要、忙态与头像徽标")
    func subagentsAffectSubtitleAndBadge() {
        let mirror = EngineMirror()
        let a = bot("a", name: "A", summary: "简介")
        let def = makeThread("a", bot: "a", kind: .default, title: "A")
        mirror.apply(.bots([a]))
        mirror.apply(.threads(ThreadDelta(upserted: [def], removedIds: [])))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "问题", threadId: "a", createdAt: base, status: .completed)
        task.reply = TaskReply(text: "最新回复", createdAt: base.addingTimeInterval(1))
        mirror.apply(.tasks([task]))
        mirror.apply(.threadStatuses(["a": BotRuntimeStatus(state: .idle)]))

        func subagent(
            _ name: String,
            state: BotRuntimeState,
            message: String? = nil,
            blockedMessage: String? = nil
        ) -> SubagentTerminalInfo {
            SubagentTerminalInfo(
                name: name,
                agentId: "codex",
                cwd: "/tmp",
                isLive: true,
                status: BotRuntimeStatus(
                    state: state,
                    blocked: blockedMessage.map { BotBlockedPrompt(kind: .question, message: $0) },
                    message: message
                )
            )
        }

        // 无子代理时展示最近回复
        #expect(ConversationPreview.subtitle(for: a, mirror: mirror) == "最新回复")
        #expect(mirror.listBadgeState(for: a) == .idle)

        // 单个运行中子代理
        mirror.apply(.subagents(["a": [subagent("sub-1", state: .working, message: "正在写代码")]]))
        #expect(ConversationPreview.subtitle(for: a, mirror: mirror) == L("子代理：正在写代码", "Subagent: 正在写代码"))
        #expect(mirror.listBadgeState(for: a) == .working)
        #expect(mirror.isThreadBusy("a"))
        #expect(!mirror.isWaitingForUser(threadId: "a"))

        // 多个运行中子代理
        mirror.apply(.subagents(["a": [
            subagent("sub-1", state: .working, message: "正在写代码"),
            subagent("sub-2", state: .running)
        ]]))
        #expect(ConversationPreview.subtitle(for: a, mirror: mirror) == L("2 个子代理工作中", "2 subagents working"))
        #expect(mirror.listBadgeState(for: a) == .working)

        // 子代理阻塞优先于工作中，徽标变为等待确认
        mirror.apply(.subagents(["a": [
            subagent("sub-1", state: .working, message: "正在写代码"),
            subagent("sub-2", state: .blocked, blockedMessage: "要执行部署吗？\n")
        ]]))
        #expect(ConversationPreview.subtitle(for: a, mirror: mirror) == L("子代理等你确认：要执行部署吗？", "Subagent needs input: 要执行部署吗？"))
        #expect(mirror.listBadgeState(for: a) == .blocked)
        #expect(mirror.isThreadBusy("a"))
        // 主 Bot 语义保持不变：聊天流仍按主 Bot 空闲判定
        #expect(!mirror.isWaitingForUser(threadId: "a"))
        #expect(mirror.status(of: a).state == .idle)

        // 子代理全部结束后回到最近回复与空闲徽标
        mirror.apply(.subagents([:]))
        #expect(ConversationPreview.subtitle(for: a, mirror: mirror) == "最新回复")
        #expect(mirror.listBadgeState(for: a) == .idle)
        #expect(!mirror.isThreadBusy("a"))
    }
}
