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
            prompt: "hi",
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
            prompt: "run",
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
            prompt: "work",
            createdAt: baseDate.addingTimeInterval(9),
            status: .running,
            postReplies: [TaskReply(text: "进度 50%", createdAt: baseDate.addingTimeInterval(10))]
        )
        let cancelled = DispatchTask(
            id: "t-cancel",
            botId: bot.id,
            botName: bot.name,
            prompt: "stop",
            createdAt: baseDate.addingTimeInterval(11),
            completedAt: baseDate.addingTimeInterval(12),
            status: .cancelled
        )
        let reset = DispatchTask.contextResetMarker(for: bot, at: baseDate.addingTimeInterval(13))
        let systemEvent = DispatchTask(
            id: "t-sys",
            botId: bot.id,
            botName: bot.name,
            prompt: "card",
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
            fromBotId: "bot-2",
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
            senderBotId: "bot-2",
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
            imSource: IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "c1", messageId: "m1", chatType: .direct),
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

    @Test("UnreadCalculator：群聊成员正式回复计未读，用户群发言不计未读")
    func groupMemberReplyCountsAsUnread() {
        let groupId = "group-1"
        let userPost = DispatchTask(
            id: "g-user",
            botId: groupId,
            botName: "项目群",
            prompt: "大家好",
            groupId: groupId,
            createdAt: baseDate.addingTimeInterval(1),
            completedAt: baseDate.addingTimeInterval(1),
            status: .completed
        )
        let memberReply = DispatchTask(
            id: "g-member",
            botId: "bot-1",
            botName: "Lulu",
            prompt: "大家好",
            groupId: groupId,
            createdAt: baseDate.addingTimeInterval(2),
            completedAt: baseDate.addingTimeInterval(4),
            status: .completed,
            reply: TaskReply(text: "收到", createdAt: baseDate.addingTimeInterval(4))
        )

        #expect(UnreadCalculator.unreadCount(for: groupId, tasks: [userPost, memberReply], surfaces: [], readCursor: baseDate) == 1)
    }

    @Test("BotStore read-cursors：亚秒精度落盘、缺失返回 nil、删 Bot 与删群自动清理")
    func storeReadCursorsLifecycle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()

        // 首次尚无文件时返回 nil（用于区分首次升级）
        #expect(store.loadReadCursors() == nil)

        let bot = makeBot(id: "bot-a")
        let group = BotGroup(id: "grp-a", name: "测试群", memberIds: ["bot-a", "bot-b"])
        try store.upsertBot(bot)
        try store.upsertGroup(group)

        let preciseDate = baseDate.addingTimeInterval(-0.001)
        try store.saveReadCursors([bot.id: preciseDate, group.id: baseDate])

        let loaded = store.loadReadCursors()
        #expect(loaded != nil)
        #expect(abs((loaded?[bot.id]?.timeIntervalSince1970 ?? 0) - preciseDate.timeIntervalSince1970) < 0.0001)
        #expect(loaded?[group.id] == baseDate)

        // 删除 Bot 与删除群时自动清理对应游标
        try store.deleteBot(id: bot.id)
        #expect(store.loadReadCursors()?[bot.id] == nil)
        #expect(store.loadReadCursors()?[group.id] == baseDate)

        try store.deleteGroup(id: group.id)
        #expect(store.loadReadCursors()?[group.id] == nil)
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

        // 群成员头像列表自动按上限截断（与群成员上限一致）
        let overLimitMembers = (1...(BotGroup.maxMembers + 1)).map { MenuBarIPC.AvatarDescriptor(name: "M\($0)", avatar: nil) }
        let groupItem = MenuBarIPC.ConversationItem(
            id: "grp-1",
            name: "研发群",
            isGroup: true,
            memberAvatars: overLimitMembers,
            unreadCount: 9,
            hotKey: nil
        )
        #expect(groupItem.memberAvatars.count == MenuBarIPC.ConversationItem.maxGroupAvatarMembers)

        let payload = MenuBarIPC.StatePayload(
            hasActiveTasks: true,
            totalUnread: 12,
            conversations: [
                MenuBarIPC.ConversationItem(
                    id: "bot-1",
                    name: "Lulu",
                    isGroup: false,
                    avatar: Bot.luluAvatar,
                    unreadCount: 3,
                    hotKey: nil
                ),
                groupItem
            ]
        )

        let encoded = MenuBarIPC.encodeState(payload)
        #expect(encoded != nil)
        #expect(encoded.flatMap(MenuBarIPC.decodeState(from:)) == payload)

        // 顶部工作点与下拉会话状态口径一致：无进行中任务但有会话处于工作中 / 待处理时也亮起
        let idleItem = MenuBarIPC.ConversationItem(id: "b1", name: "Lulu", isGroup: false, unreadCount: 0)
        let workingItem = MenuBarIPC.ConversationItem(id: "b2", name: "Lumi", isGroup: false, unreadCount: 0, activity: L("工作中", "Working"))
        let blockedItem = MenuBarIPC.ConversationItem(id: "b3", name: "Dev", isGroup: false, unreadCount: 0, activity: L("待处理", "Needs Action"))
        #expect(!MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 1, conversations: [idleItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem, workingItem]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleItem, blockedItem]))
    }
}
