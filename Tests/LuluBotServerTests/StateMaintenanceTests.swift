import Foundation
import Testing
@testable import LuluBotCore
import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("状态维护")
struct StateMaintenanceTests {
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

    /// 读取 Bot 工作目录 topics/ 下唯一归档文件的消息行
    private func readTopicEntries(workspacePath: String) throws -> [TopicArchiveEntry] {
        let directory = URL(fileURLWithPath: workspacePath, isDirectory: true).appendingPathComponent("topics")
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try text.split(separator: "\n").map {
            try decoder.decode(TopicArchiveEntry.self, from: Data($0.utf8))
        }
    }

    /// 造一条进行中的任务
    private func makeRunningTask(_ engine: BotEngine, bot: Bot) throws -> DispatchTask {
        let task = DispatchTask(
            botId: bot.id,
            botName: bot.name,
            prompt: "你好",
            inboxDirPath: "",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            status: .running
        )
        try engine.store.upsertTask(task)
        engine.storeDidChange()
        return task
    }

    @Test("任务终态时固化 Agent 绑定，topics 行带上这些字段")
    func terminalTaskCapturesAgentBinding() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "claude-code", instructions: nil)
        engine.storeDidChange()
        try engine.store.recordAgentSession(terminal: bot.herdrSessionName, conversationId: "raw-session-id")
        let task = try makeRunningTask(engine, bot: bot)

        engine.failTask(task.id, reason: "boom")

        let ended = try #require(engine.store.loadTasks().first { $0.id == task.id })
        #expect(ended.agentId == "claude-code")
        #expect(ended.agentName == "Claude Code")
        #expect(ended.integration == "claudeCode")
        #expect(ended.agentSessionId == "raw-session-id")
        #expect(ended.cwd == bot.workspacePath)

        let entries = try readTopicEntries(workspacePath: bot.workspacePath)
        #expect(entries.count == 1)
        #expect(entries.first?.agentId == "claude-code")
        #expect(entries.first?.agentName == "Claude Code")
        #expect(entries.first?.integration == "claudeCode")
        #expect(entries.first?.agentSessionId == "raw-session-id")
        #expect(entries.first?.cwd == bot.workspacePath)
    }

    @Test("切换 Agent 后旧任务仍保留当时的绑定")
    func switchingAgentKeepsOldTaskBinding() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "claude-code", instructions: nil)
        engine.storeDidChange()
        try engine.store.recordAgentSession(terminal: bot.herdrSessionName, conversationId: "raw-session-id")
        let task = try makeRunningTask(engine, bot: bot)
        engine.failTask(task.id, reason: "boom")

        let codex = try #require(engine.store.loadAgents().first { $0.id == "codex" })
        engine.switchBotAgent(bot, to: codex)

        let afterSwitch = try #require(engine.store.loadTasks().first { $0.id == task.id })
        #expect(afterSwitch.agentId == "claude-code")
        #expect(afterSwitch.agentName == "Claude Code")
        #expect(afterSwitch.integration == "claudeCode")
        #expect(afterSwitch.agentSessionId == "raw-session-id")
    }

    @Test("没有 agent-sessions 记录时回落到 Bot 的有效会话 id")
    func terminalTaskFallsBackToEffectiveSession() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "claude-code", instructions: nil)
        engine.storeDidChange()
        let task = try makeRunningTask(engine, bot: bot)

        engine.failTask(task.id, reason: "boom")

        let ended = try #require(engine.store.loadTasks().first { $0.id == task.id })
        #expect(ended.agentSessionId == bot.effectiveSessionId)
    }

    @Test("删除 Bot 同时移除它在所有群里的成员关系")
    func deleteBotRemovesGroupMembership() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let botA = try engine.dispatcher.createBot(name: "A", summary: nil, agentId: "codex", instructions: nil)
        let botB = try engine.dispatcher.createBot(name: "B", summary: nil, agentId: "codex", instructions: nil)
        engine.storeDidChange()
        let group = try engine.createGroup(name: "群", memberIds: [botA.id, botB.id])

        engine.deleteBot(botA)

        #expect(!engine.bots.contains { $0.id == botA.id })
        #expect(engine.groups.first { $0.id == group.id }?.memberIds == [botB.id])
        #expect(engine.store.loadGroups().first { $0.id == group.id }?.memberIds == [botB.id])
    }

    @Test("终态任务残留的 active blocking 卡片在启动收口时置为已取消，进行中任务保留")
    func normalizesStaleBlockingSurfaces() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        engine.storeDidChange()

        let ended = try engine.store.writeInboxBundle(for: bot, prompt: "做完了", context: ContextEnvelope())
        _ = try engine.store.updateTask(id: ended.id) { $0.status = .completed; $0.completedAt = Date() }
        try engine.store.upsertSurface(BotSurface(
            id: "surf-ended", botId: bot.id, taskId: ended.id, mode: .blocking, components: []
        ))

        let running = try engine.store.writeInboxBundle(for: bot, prompt: "进行中", context: ContextEnvelope())
        _ = try engine.store.updateTask(id: running.id) { $0.status = .running }
        try engine.store.upsertSurface(BotSurface(
            id: "surf-running", botId: bot.id, taskId: running.id, mode: .blocking, components: []
        ))
        engine.storeDidChange()

        engine.normalizeStaleBlockingSurfaces()

        #expect(engine.store.surface(id: "surf-ended")?.status == .dismissed)
        #expect(engine.store.surface(id: "surf-running")?.status == .active)
    }

    @Test("taskHistory 分页读取窗口外的 tasks.json 余量与归档")
    func taskHistoryPaging() async throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<260 {
            try engine.store.upsertTask(DispatchTask(
                botId: bot.id, botName: bot.name, prompt: "\(index)", inboxDirPath: "",
                createdAt: base.addingTimeInterval(TimeInterval(index)),
                completedAt: base.addingTimeInterval(TimeInterval(index)),
                status: .completed
            ))
        }
        engine.storeDidChange()

        let first = await engine.taskHistory(conversationId: bot.id, beforeTaskId: nil, limit: 100)
        #expect(first.tasks.count == 100)
        #expect(first.tasks.first?.prompt == "160")
        #expect(first.hasMore)

        let third = await engine.taskHistory(conversationId: bot.id, beforeTaskId: first.tasks.first?.id, limit: 200)
        #expect(third.tasks.count == 160)
        #expect(third.tasks.first?.prompt == "0")
        #expect(!third.hasMore)
    }
}
