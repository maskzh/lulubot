import Foundation
import Testing
@testable import LuluBotCore
import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("BotEngine 已读/未读游标与通知同步")
struct ReadCursorEngineTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    private func makeEngine() throws -> (BotEngine, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        return (BotEngine(store: store, dispatcher: dispatcher), root)
    }

    @Test("首次启动无 read-cursors.json 时把存量历史初始化为已读，不产生满屏未读")
    func initialBootMarksExistingHistoryAsRead() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }

        let bot = try engine.dispatcher.createBot(name: "Lulu", summary: nil, agentId: "codex", instructions: nil)
        let oldTime = Date(timeIntervalSince1970: 1_700_000_000)
        try engine.store.upsertTask(DispatchTask(
            id: "old-task",
            botId: bot.id,
            botName: bot.name,
            prompt: "旧消息",
            inboxDirPath: "",
            createdAt: oldTime,
            completedAt: oldTime.addingTimeInterval(5),
            status: .completed,
            reply: TaskReply(text: "旧回复", createdAt: oldTime.addingTimeInterval(5))
        ))

        engine.reloadFromStore()
        engine.initializeReadCursorsIfNeeded(now: oldTime.addingTimeInterval(100))

        #expect(engine.store.loadReadCursors() != nil)
        let unread = UnreadCalculator.unreadCount(
            for: bot.id,
            tasks: engine.tasks,
            surfaces: engine.surfaces,
            readCursor: engine.readCursors[bot.id]
        )
        #expect(unread == 0)
    }

    @Test("markRead 单调前进并广播清通知；markUnread 回退游标使最新回复重现 1 条未读")
    func markReadMonotonicAndMarkUnreadRollback() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }

        let bot = try engine.createBot(agent: ExternalAgent.builtins[0])
        let t1 = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 10)
        let t2 = t1.addingTimeInterval(5)

        try engine.store.upsertTask(DispatchTask(
            id: "r1",
            botId: bot.id,
            botName: bot.name,
            prompt: "q1",
            inboxDirPath: "",
            createdAt: t1,
            completedAt: t1,
            status: .completed,
            reply: TaskReply(text: "a1", createdAt: t1)
        ))
        try engine.store.upsertTask(DispatchTask(
            id: "r2",
            botId: bot.id,
            botName: bot.name,
            prompt: "q2",
            inboxDirPath: "",
            createdAt: t2,
            completedAt: t2,
            status: .completed,
            reply: TaskReply(text: "a2", createdAt: t2)
        ))
        engine.reloadFromStore()

        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: engine.tasks, surfaces: [], readCursor: engine.readCursors[bot.id]) == 2)

        var events: [EngineEvent] = []
        engine.onEvent = { events.append($0) }

        // 推进到 t2
        engine.markRead(conversationId: bot.id, at: t2)
        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: engine.tasks, surfaces: [], readCursor: engine.readCursors[bot.id]) == 0)
        #expect(events.contains { if case .clearNotifications(let id) = $0 { id == bot.id } else { false } })

        // 传入更旧的时间 t1 不得回退已读游标
        events.removeAll()
        engine.markRead(conversationId: bot.id, at: t1)
        #expect(engine.readCursors[bot.id] == t2)
        #expect(events.isEmpty)

        // 手动标为未读：回退到 t2 - 0.001，仅最新一条变为未读
        engine.markUnread(conversationId: bot.id)
        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: engine.tasks, surfaces: [], readCursor: engine.readCursors[bot.id]) == 1)

        // 验证落盘后重新加载仍精确为 1 条未读
        let reloaded = engine.store.loadReadCursors()?[bot.id]
        #expect(UnreadCalculator.unreadCount(for: bot.id, tasks: engine.tasks, surfaces: [], readCursor: reloaded) == 1)
    }

    @Test("用户提交阻塞卡片或群发言自动推进已读游标")
    func userInteractionAdvancesReadCursor() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }

        let bot1 = try engine.createBot(agent: ExternalAgent.builtins[0])
        let bot2 = try engine.createBot(agent: ExternalAgent.builtins[0])
        let group = try engine.createGroup(name: "讨论组", memberIds: [bot1.id, bot2.id])

        let later = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 20)
        let card = BotSurface(
            id: "card-1",
            botId: bot1.id,
            mode: .blocking,
            status: .active,
            components: [],
            createdAt: later
        )
        try engine.store.upsertSurface(card)
        engine.reloadFromStore()
        #expect(UnreadCalculator.unreadCount(for: bot1.id, tasks: engine.tasks, surfaces: engine.surfaces, readCursor: engine.readCursors[bot1.id]) == 1)

        engine.dismissSurface(card)
        #expect(UnreadCalculator.unreadCount(for: bot1.id, tasks: engine.tasks, surfaces: engine.surfaces, readCursor: engine.readCursors[bot1.id]) == 0)

        // 群成员回复产生未读，用户在群发言后自动清零
        try engine.store.upsertTask(DispatchTask(
            id: "g-reply",
            botId: bot1.id,
            botName: bot1.name,
            prompt: "hi",
            groupId: group.id,
            inboxDirPath: "",
            createdAt: later,
            completedAt: later,
            status: .completed,
            reply: TaskReply(text: "群回复", createdAt: later)
        ))
        engine.reloadFromStore()
        #expect(UnreadCalculator.unreadCount(for: group.id, tasks: engine.tasks, surfaces: [], readCursor: engine.readCursors[group.id]) == 1)

        try engine.postGroupMessage(groupId: group.id, prompt: "收到", segments: nil, context: ContextEnvelope())
        #expect(UnreadCalculator.unreadCount(for: group.id, tasks: engine.tasks, surfaces: [], readCursor: engine.readCursors[group.id]) == 0)
    }
}
