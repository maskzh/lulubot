import Foundation
import Testing
@testable import LuluBotCore

@Suite("未读计算、已读游标存储与 MenuBar 载荷")
struct UnreadAndMenuBarTests {
    private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    private func makeBot(id: String = "bot-1", name: String = "Lulu") -> Bot {
        Bot(id: id, name: name, agentId: "codex", workspacePath: "/tmp/\(id)")
    }

    @Test("UnreadCalculator：精准区分计未读与不计未读的各类事件")
    func unreadCalculatorEventFiltering() {
        let bot = makeBot()
        let cursor = baseDate

        // 计未读：1) 单聊正式 reply
        let directReply = DispatchTask(
            id: "t-reply",
            botId: bot.id,
            botName: bot.name,
            prompt: "hi", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(1),
            completedAt: baseDate.addingTimeInterval(2),
            status: .completed,
            reply: TaskReply(text: "hello", createdAt: baseDate.addingTimeInterval(2))
        )
        // 计未读：2) 主动/定时推送 proactiveMessage
        let proactive = DispatchTask.proactiveMessage(
            for: bot,
            text: "早报来啦",
            label: "定时任务 · 早报",
            at: baseDate.addingTimeInterval(5)
        )
        // 计未读：3) 任务失败
        let failed = DispatchTask(
            id: "t-fail",
            botId: bot.id,
            botName: bot.name,
            prompt: "run", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(6),
            completedAt: baseDate.addingTimeInterval(8),
            status: .failed,
            errorMessage: "timeout"
        )
        // 不计未读：过程 post(task_id:)、进行中、取消、新话题、系统事件、Bot 间协作、外部 IM
        let postOnly = DispatchTask(
            id: "t-post",
            botId: bot.id,
            botName: bot.name,
            prompt: "work", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(9),
            status: .running,
            postReplies: [TaskReply(text: "进度 50%", createdAt: baseDate.addingTimeInterval(10))]
        )
        let cancelled = DispatchTask(
            id: "t-cancel",
            botId: bot.id,
            botName: bot.name,
            prompt: "stop", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(11),
            completedAt: baseDate.addingTimeInterval(12),
            status: .cancelled
        )
        let reset = DispatchTask.contextResetMarker(for: bot, at: baseDate.addingTimeInterval(13))
        let systemEvent = DispatchTask(
            id: "t-sys",
            botId: bot.id,
            botName: bot.name,
            prompt: "card", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(14),
            completedAt: baseDate.addingTimeInterval(15),
            status: .completed,
            reply: TaskReply(text: "done", createdAt: baseDate.addingTimeInterval(15)),
            isSystemEvent: true
        )
        let fromBot = DispatchTask(
            id: "t-from-bot",
            botId: bot.id,
            botName: bot.name,
            prompt: "delegate",
            fromBotId: "bot-2", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(16),
            completedAt: baseDate.addingTimeInterval(17),
            status: .completed,
            reply: TaskReply(text: "internal", createdAt: baseDate.addingTimeInterval(17))
        )
        let senderBot = DispatchTask(
            id: "t-sender-bot",
            botId: bot.id,
            botName: bot.name,
            prompt: "forwarded",
            senderBotId: "bot-2", threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(18),
            completedAt: baseDate.addingTimeInterval(19),
            status: .completed,
            reply: TaskReply(text: "reply", createdAt: baseDate.addingTimeInterval(19))
        )
        let imTask = DispatchTask(
            id: "t-im",
            botId: bot.id,
            botName: bot.name,
            prompt: "feishu",
            imSource: IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "c1", messageId: "m1", chatType: .direct), threadId: bot.id,
            createdAt: baseDate.addingTimeInterval(20),
            completedAt: baseDate.addingTimeInterval(21),
            status: .completed,
            reply: TaskReply(text: "im reply", createdAt: baseDate.addingTimeInterval(21))
        )

        // 计未读：4) 待作答的 blocking 活跃卡片（非 IM）；已解决或 interactive 不计
        let activeBlocking = BotSurface(
            id: "s-active",
            botId: bot.id,
            mode: .blocking,
            status: .active,
            components: [],
            createdAt: baseDate.addingTimeInterval(22)
        )
        let resolvedBlocking = BotSurface(
            id: "s-resolved",
            botId: bot.id,
            mode: .blocking,
            status: .resolved,
            components: [],
            createdAt: baseDate.addingTimeInterval(23)
        )
        let interactiveCard = BotSurface(
            id: "s-inter",
            botId: bot.id,
            mode: .interactive,
            status: .active,
            components: [],
            createdAt: baseDate.addingTimeInterval(24)
        )

        let tasks = [directReply, proactive, failed, postOnly, cancelled, reset, systemEvent, fromBot, senderBot, imTask]
        let surfaces = [activeBlocking, resolvedBlocking, interactiveCard]

        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: tasks, surfaces: surfaces, readCursor: cursor) == 4)
        // readCursor 为 nil 时恒返回 0
        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: tasks, surfaces: surfaces, readCursor: nil) == 0)
    }

    @Test("UnreadCalculator：不同话题的未读独立计算，互不干扰")
    func threadUnreadIsolation() {
        let threadA = "thread-a"
        let threadB = "thread-b"
        let taskA = DispatchTask(
            id: "t-a",
            botId: "bot-1",
            botName: "Lulu",
            prompt: "话题 A",
            threadId: threadA,
            createdAt: baseDate.addingTimeInterval(1),
            completedAt: baseDate.addingTimeInterval(3),
            status: .completed,
            reply: TaskReply(text: "A 回复", createdAt: baseDate.addingTimeInterval(3))
        )
        let taskB = DispatchTask(
            id: "t-b",
            botId: "bot-1",
            botName: "Lulu",
            prompt: "话题 B",
            threadId: threadB,
            createdAt: baseDate.addingTimeInterval(2),
            completedAt: baseDate.addingTimeInterval(4),
            status: .completed,
            reply: TaskReply(text: "B 回复", createdAt: baseDate.addingTimeInterval(4))
        )
        let both = [taskA, taskB]
        #expect(UnreadCalculator.unreadCount(for: threadA, tasks: both, surfaces: [], readCursor: baseDate) == 1)
        #expect(UnreadCalculator.unreadCount(for: threadB, tasks: both, surfaces: [], readCursor: baseDate) == 1)
        #expect(UnreadCalculator.unreadCount(for: threadA, tasks: [taskB], surfaces: [], readCursor: baseDate) == 0)
    }

    @Test("MenuBarIPC：结构化载荷编解码、图标模式、未读数字格式化与头像描述")
    func menuBarIPCPayloadAndAvatars() {
        #expect(MenuBarIPC.StatusIconMode.resolve(hasActiveTasks: true) == .working)
        #expect(MenuBarIPC.StatusIconMode.resolve(hasActiveTasks: false) == .idle)

        #expect(MenuBarIPC.unreadTitle(for: 0) == "")
        #expect(MenuBarIPC.unreadTitle(for: 7) == "7")
        #expect(MenuBarIPC.unreadTitle(for: 99) == "99")
        #expect(MenuBarIPC.unreadTitle(for: 100) == "99+")

        let luluDescriptor = MenuBarIPC.AvatarDescriptor(name: "Lulu", avatar: Bot.luluAvatar)
        let emojiDescriptor = MenuBarIPC.AvatarDescriptor(name: "Coder", avatar: "🦊")
        #expect(luluDescriptor.usesLuluAvatar == true)
        #expect(emojiDescriptor.usesLuluAvatar == false)

        let payload = MenuBarIPC.StatePayload(
            hasActiveTasks: true,
            totalUnread: 12,
            conversations: [
                MenuBarIPC.ConversationItem(
                    id: "bot-1",
                    name: "Lulu",
                    avatar: Bot.luluAvatar,
                    unreadCount: 3,
                    hotKey: nil
                )
            ],
            language: .english,
            quickEntryHotKey: HotKeyCombo(keyCode: 49, modifiers: 1 << 19, display: "⌥Space")
        )

        let encoded = MenuBarIPC.encodeState(payload)
        #expect(encoded != nil)
        #expect(encoded.flatMap(MenuBarIPC.decodeState(from:)) == payload)

        // 顶部工作点与下拉会话状态口径一致：无进行中任务但有会话处于工作中 / 待处理时也亮起
        let idleItem = MenuBarIPC.ConversationItem(id: "b1", name: "Lulu", unreadCount: 0)
        let workingItem = MenuBarIPC.ConversationItem(id: "b2", name: "Lumi", unreadCount: 0, activity: L("工作中", "Working"))
        let blockedItem = MenuBarIPC.ConversationItem(id: "b3", name: "Dev", unreadCount: 0, activity: L("待处理", "Needs Action"))
        #expect(!MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 1, conversations: [idleItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem, workingItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem, blockedItem]))
    }
}
