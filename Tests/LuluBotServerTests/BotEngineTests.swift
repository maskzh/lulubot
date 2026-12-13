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
        let task = try engine.store.writeTask(for: bot, prompt: "看一下发布")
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

        try engine.dispatchUserMessage(to: bot, prompt: "第一条", displayPrompt: "第一条", segments: nil)
        try engine.dispatchUserMessage(to: bot, prompt: "补充一句", displayPrompt: "补充一句", segments: nil)

        let userTasks = engine.tasks.filter { $0.botId == bot.id }
        #expect(userTasks.count == 1)
        #expect(userTasks.first?.followUps.map(\.displayPrompt) == ["补充一句"])
        #expect(engine.botStatuses[bot.id]?.state == .working)
    }

    @Test("立即发送标记只进入补充记录：没有进行中任务时照常新建任务")
    func sendNowOnlyAppliesToFollowUps() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        engine.storeDidChange()

        // 没有进行中任务：立即发送等同普通发送，不产生补充（也就不会补键）
        try engine.dispatchUserMessage(to: bot, prompt: "现在发", displayPrompt: "现在发", segments: nil, sendNow: true)
        let first = try #require(engine.tasks.first { $0.botId == bot.id })
        #expect(first.followUps.isEmpty)

        // 有进行中任务：成为带立即发送标记的补充
        try engine.dispatchUserMessage(to: bot, prompt: "马上改", displayPrompt: "马上改", segments: nil, sendNow: true)
        let merged = try #require(engine.tasks.first { $0.id == first.id })
        #expect(merged.followUps.map(\.sendNow) == [true])
    }

    @Test("竞态窗口：store.setReply 落盘后、未触发 storeDidChange 前派发新消息，旧任务收口完成且新消息独立建任务")
    func dispatchUserMessageAfterUnobservedReplyCompletesOldAndCreatesNewTask() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        engine.storeDidChange()

        try engine.dispatchUserMessage(to: bot, prompt: "第一条", displayPrompt: "第一条", segments: nil)
        let firstTask = try #require(engine.tasks.first { $0.botId == bot.id })
        #expect(firstTask.status == .running)

        // 模拟 MCP 进程直接落盘 reply，尚未触发 engine.storeDidChange()
        #expect(try engine.store.setReply(toTask: firstTask.id, text: "第一条已回复"))
        #expect(engine.tasks.first { $0.id == firstTask.id }?.reply == nil)

        try engine.dispatchUserMessage(to: bot, prompt: "第二条", displayPrompt: "第二条", segments: nil)

        let userTasks = engine.tasks.filter { $0.botId == bot.id }
        #expect(userTasks.count == 2)
        let updatedFirst = try #require(userTasks.first { $0.id == firstTask.id })
        let secondTask = try #require(userTasks.first { $0.id != firstTask.id })
        #expect(updatedFirst.status == .completed)
        #expect(updatedFirst.followUps.isEmpty)
        #expect(secondTask.prompt == "第二条")
        #expect(secondTask.followUps.isEmpty)
    }

    @Test("手动执行目标 Bot 已不存在的定时任务：只推送提示，不改动任务")
    func runScheduleForMissingBotToasts() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        var toasts: [String] = []
        engine.onEvent = { if case .toast(let message, _) = $0 { toasts.append(message) } }
        let schedule = BotSchedule(id: "s1", botId: "missing", name: "日报", kind: .cron(expression: "0 9 * * *"), prompt: "写日报")

        engine.runScheduleNow(schedule)

        #expect(toasts.count == 1)
        #expect(engine.schedules.isEmpty)
    }

    @Test("开启新话题的提示带所属会话，只在该 Bot 的对话里显示")
    func resetContextToastIsScopedToBot() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "A", summary: nil, agentId: "codex", instructions: nil)
        engine.reloadFromStore()
        var scopes: [String?] = []
        engine.onEvent = { if case .toast(_, let conversationId) = $0 { scopes.append(conversationId) } }

        engine.resetBotContext(bot)

        #expect(scopes == [bot.id])
    }

    @Test("独立后台定时会话执行中时跳过同任务重叠触发，避免每分钟堆积锁死执行中")
    func checkDueSchedulesSkipsOverlappedCronWhileSessionWorking() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Lulu", summary: nil, agentId: "codex", instructions: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-poll-0001",
            botId: bot.id,
            name: "飞书轮询",
            kind: .cron(expression: "* * * * *"),
            prompt: "轮询飞书",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now.addingTimeInterval(-120),
            lastFiredAt: now.addingTimeInterval(-60),
            nextFireAt: now,
            lastStatus: .triggered,
            fireCount: 10
        )
        try engine.store.upsertSchedule(schedule)
        engine.reloadFromStore()
        // 模拟该任务的会话仍在执行上一轮
        engine.scheduleSessionStatuses[schedule.id] = BotRuntimeStatus(state: .working, message: "轮询中")

        engine.checkDueSchedules(now: now)

        let after = try #require(engine.store.schedule(id: schedule.id))
        #expect(after.enabled == true)
        #expect(after.fireCount == 10)
        #expect(after.nextFireAt != nil)
        #expect((after.nextFireAt ?? .distantPast) > now)
        #expect(!engine.firingScheduleIds.contains(schedule.id))
    }

    @Test("暂停正在执行的独立定时任务：立即落盘暂停、清除执行态并停掉该任务的会话")
    func pauseRunningIsolatedSchedulePersistsAndStopsSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logFile = root.appendingPathComponent("hc-calls.log")
        // 假的 hc：interrupt 后 get 仍返回 working（模拟队列堆积），kill 后再 get 返回 finished
        let killedFlag = root.appendingPathComponent("killed.flag")
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile.path)"
        case "$1" in
          interrupt)
            exit 0
            ;;
          kill)
            touch "\(killedFlag.path)"
            exit 0
            ;;
          rm)
            exit 0
            ;;
          get)
            if [ -f "\(killedFlag.path)" ]; then
              echo '{"state":"finished","exit_code":0}'
            else
              echo '{"state":"live","status":{"state":"working","msg":"Polling"}}'
            fi
            exit 0
            ;;
          *)
            echo '{}'
            exit 0
            ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []),
            helpers: helpers
        )
        let engine = BotEngine(store: store, dispatcher: dispatcher)
        let bot = try dispatcher.createBot(name: "Lulu", summary: nil, agentId: "codex", instructions: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-poll-0002",
            botId: bot.id,
            name: "飞书轮询",
            kind: .cron(expression: "* * * * *"),
            prompt: "轮询飞书",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now.addingTimeInterval(-120),
            nextFireAt: now.addingTimeInterval(30)
        )
        try store.upsertSchedule(schedule)
        engine.reloadFromStore()
        engine.scheduleSessionStatuses[schedule.id] = BotRuntimeStatus(state: .working, message: "Polling")
        let schedName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id)

        engine.toggleScheduleEnabled(schedule)

        // 1. 立即落盘暂停且清除卡死中的执行状态
        let stored = try #require(store.schedule(id: schedule.id))
        #expect(stored.enabled == false)
        #expect(stored.nextFireAt == nil)
        #expect(engine.scheduleSessionStatuses[schedule.id] == nil)

        // 2. 等待后台停止动作完成（高负载并发测试下轮询等待，避免固定 sleep 时序抖动）
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            if calls.contains("kill \(schedName)") { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        #expect(calls.contains("kill \(schedName)"))

        // 3. 即使后续触发周期到来，也不会被误改回启用或再次触发
        engine.checkDueSchedules(now: now.addingTimeInterval(120))
        let afterTick = try #require(store.schedule(id: schedule.id))
        #expect(afterTick.enabled == false)
        #expect(afterTick.nextFireAt == nil)
        #expect(afterTick.fireCount == 0)
    }

    @Test("磁盘已暂停但内存尚未同步时，checkDueSchedules 不得覆写或触发已暂停任务")
    func checkDueSchedulesDoesNotOverwriteExternallyPausedSchedule() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Lulu", summary: nil, agentId: "codex", instructions: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-poll-0003",
            botId: bot.id,
            name: "飞书轮询",
            kind: .cron(expression: "* * * * *"),
            prompt: "轮询飞书",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now.addingTimeInterval(-120),
            nextFireAt: now
        )
        try engine.store.upsertSchedule(schedule)
        engine.reloadFromStore()

        // 外部进程（如 MCP 或另一请求）先一步把磁盘上的任务暂停
        _ = try engine.store.updateSchedule(id: schedule.id) {
            $0.enabled = false
            $0.nextFireAt = nil
        }

        engine.checkDueSchedules(now: now)

        let stored = try #require(engine.store.schedule(id: schedule.id))
        #expect(stored.enabled == false)
        #expect(stored.nextFireAt == nil)
        #expect(stored.fireCount == 0)
    }

    @Test("触发定时任务时记录 activeScheduleId，会话空闲或删除任务后清除")
    func activeScheduleIdLifecycleAcrossRunIdleAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let stateFile = root.appendingPathComponent("term-state.txt")
        try "working".write(to: stateFile, atomically: true, encoding: .utf8)
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        case "$1" in
          get)
            STATE=$(cat "\(stateFile.path)" 2>/dev/null || echo "idle")
            if [ "$STATE" = "working" ]; then
              echo '{"state":"live","status":{"state":"working","msg":"Polling"}}'
            else
              echo '{"state":"live","status":{"state":"done"}}'
            fi
            exit 0
            ;;
          send)
            echo '{"turn":1}'
            exit 0
            ;;
          *)
            echo '{}'
            exit 0
            ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []),
            helpers: helpers
        )
        let engine = BotEngine(store: store, dispatcher: dispatcher)
        let bot = try dispatcher.createBot(name: "Lulu", summary: nil, agentId: "codex", instructions: nil)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-active-0001",
            botId: bot.id,
            name: "飞书轮询",
            kind: .cron(expression: "* * * * *"),
            prompt: "轮询飞书",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now.addingTimeInterval(-60),
            nextFireAt: now
        )
        try store.upsertSchedule(schedule)
        engine.reloadFromStore()

        // 1. 触发后立即在 scheduleSessionStatuses 中标记 activeScheduleId
        engine.checkDueSchedules(now: now)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.activeScheduleId == schedule.id)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.state == .working)

        // 2. 刷新状态仍为 working 时保持 activeScheduleId
        await engine.refreshBotStates(terminalName: Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id))
        #expect(engine.scheduleSessionStatuses[schedule.id]?.state == .working)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.activeScheduleId == schedule.id)

        // 3. 终端回到空闲后自动清除 activeScheduleId
        try "idle".write(to: stateFile, atomically: true, encoding: .utf8)
        await engine.refreshBotStates(terminalName: Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id))
        #expect(engine.scheduleSessionStatuses[schedule.id]?.state == .idle)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.activeScheduleId == nil)

        // 4. 再次运行后直接删除任务：立即清除 activeScheduleId 与 working 状态
        try "working".write(to: stateFile, atomically: true, encoding: .utf8)
        engine.runScheduleNow(schedule)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.activeScheduleId == schedule.id)
        engine.deleteSchedule(schedule)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.activeScheduleId == nil)
        #expect(engine.scheduleSessionStatuses[schedule.id]?.state != .working)
    }

    @Test("任务取消、失败与开启新话题时自动收口遗留的活跃 blocking 卡片，不影响 interactive 卡片")
    func endedTaskAndResetDismissActiveBlockingSurfaces() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = try engine.dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)

        // 场景 1：cancelTask 收口对应任务及无 taskId 的遗留 blocking 卡片，保留 interactive 卡片
        let cancelledTask = try engine.store.writeTask(for: bot, prompt: "任务 A")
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
        let failedTask = try engine.store.writeTask(for: bot, prompt: "任务 B")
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
