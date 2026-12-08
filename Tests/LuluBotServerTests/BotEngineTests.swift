import Foundation
import Testing
@testable import LuluBotCore
import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("BotEngine 业务编排")
struct BotEngineTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 临时数据目录 + 不可用的 herdr（投递会失败，但不影响状态与事件判定）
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

    @Test("其他进程写入回复后同步：进行中任务立即完成，推送任务列表与回复通知")
    func storeChangeCompletesRepliedTask() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let task = try engine.store.writeInboxBundle(for: bot, prompt: "看一下发布", context: ContextEnvelope())
        _ = try engine.store.updateTask(id: task.id) { $0.status = .running }
        var events: [EngineEvent] = []
        engine.onEvent = { events.append($0) }
        engine.storeDidChange()
        #expect(engine.tasks.first { $0.id == task.id }?.status == .running)

        _ = try engine.store.setReply(toTask: task.id, text: "已发布")
        engine.storeDidChange()

        #expect(engine.tasks.first { $0.id == task.id }?.status == .completed)
        let replied = events.contains {
            if case .notify(.reply(let summary), let botId, _) = $0 { summary == "已发布" && botId == bot.id } else { false }
        }
        #expect(replied)
        let pushedCompleted = events.contains {
            switch $0 {
            case .tasks(let list): list.contains { $0.id == task.id && $0.status == .completed }
            case .tasksChanged(let delta): delta.upserted.contains { $0.id == task.id && $0.status == .completed }
            default: false
            }
        }
        #expect(pushedCompleted)
    }

    @Test("用户发起的任务尚未回复时再发消息：并入为补充，不新建任务")
    func userMessageMergesIntoRunningTask() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        engine.storeDidChange()

        try engine.dispatchUserMessage(to: bot, prompt: "第一条", displayPrompt: "第一条", segments: nil, context: ContextEnvelope())
        try engine.dispatchUserMessage(to: bot, prompt: "补充一句", displayPrompt: "补充一句", segments: nil, context: ContextEnvelope())

        let userTasks = engine.tasks.filter { $0.botId == bot.id }
        #expect(userTasks.count == 1)
        #expect(userTasks.first?.followUps.map(\.displayPrompt) == ["补充一句"])
        #expect(engine.botStatuses[bot.id]?.state == .working)
    }

    @Test("手动执行目标 Bot 已不存在的定时任务：只推送提示，不改动任务")
    func runScheduleForMissingBotToasts() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        var toasts: [String] = []
        engine.onEvent = { if case .toast(let message) = $0 { toasts.append(message) } }
        let schedule = BotSchedule(id: "s1", botId: "missing", name: "日报", kind: .cron(expression: "0 9 * * *"), prompt: "写日报")

        engine.runScheduleNow(schedule)

        #expect(toasts.count == 1)
        #expect(engine.schedules.isEmpty)
    }

    @Test("任务取消、失败与开启新话题时自动收口遗留的活跃 blocking 卡片，不影响 interactive 卡片")
    func endedTaskAndResetDismissActiveBlockingSurfaces() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)

        // 场景 1：cancelTask 收口对应任务及无 taskId 的遗留 blocking 卡片，保留 interactive 卡片
        let cancelledTask = try engine.store.writeInboxBundle(for: bot, prompt: "任务 A", context: ContextEnvelope())
        _ = try engine.store.updateTask(id: cancelledTask.id) { $0.status = .running }
        try engine.store.upsertSurface(BotSurface(id: "blk-cancel-linked", botId: bot.id, taskId: cancelledTask.id, mode: .blocking, status: .active, components: []))
        try engine.store.upsertSurface(BotSurface(id: "blk-cancel-unlinked", botId: bot.id, taskId: nil, mode: .blocking, status: .active, components: []))
        try engine.store.upsertSurface(BotSurface(id: "int-keep", botId: bot.id, taskId: cancelledTask.id, mode: .interactive, status: .active, components: []))
        engine.storeDidChange()

        engine.cancelTask(cancelledTask)
        #expect(engine.store.surface(id: "blk-cancel-linked")?.status == .dismissed)
        #expect(engine.store.surface(id: "blk-cancel-unlinked")?.status == .dismissed)
        #expect(engine.store.surface(id: "int-keep")?.status == .active)

        // 场景 2：failTask 收口对应任务的活跃 blocking 卡片
        let failedTask = try engine.store.writeInboxBundle(for: bot, prompt: "任务 B", context: ContextEnvelope())
        _ = try engine.store.updateTask(id: failedTask.id) { $0.status = .running }
        try engine.store.upsertSurface(BotSurface(id: "blk-fail", botId: bot.id, taskId: failedTask.id, mode: .blocking, status: .active, components: []))
        engine.storeDidChange()

        engine.failTask(failedTask.id, reason: "执行失败")
        #expect(engine.store.surface(id: "blk-fail")?.status == .dismissed)

        // 场景 3：resetBotContext 收口该 Bot 所有遗留的活跃 blocking 卡片
        try engine.store.upsertSurface(BotSurface(id: "blk-reset", botId: bot.id, taskId: nil, mode: .blocking, status: .active, components: []))
        engine.storeDidChange()

        engine.resetBotContext(bot)
        #expect(engine.store.surface(id: "blk-reset")?.status == .dismissed)
        #expect(engine.store.surface(id: "int-keep")?.status == .active)
    }
}

@MainActor
@Suite("BotEngine 退出")
struct BotEngineStopTests {
    @Test("server 退出前 stop：结束 herdr 事件跟随进程且不再重连，herdr-core 照常运行")
    func stopTerminatesEventFollower() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // 假的 hc：events 一直挂着，其余子命令立即返回
        let hc = root.appendingPathComponent("fake-hc")
        try "#!/bin/sh\n[ \"$1\" = events ] && exec sleep 30\necho '{}'\n".write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []),
            helpers: LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")
        )
        let engine = BotEngine(store: store, dispatcher: dispatcher)
        engine.start()
        let follower = try #require(engine.eventsProcess)
        #expect(follower.isRunning)

        engine.stop()
        try await Task.sleep(for: .milliseconds(1500))

        #expect(!follower.isRunning)
        #expect(engine.eventsProcess?.isRunning != true)
    }
}
