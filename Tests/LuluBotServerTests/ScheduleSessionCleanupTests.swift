import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotServer

@MainActor
@Suite("定时任务一任务一会话：并行、换代与回收")
struct ScheduleSessionCleanupTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 创建带假 `hc` 的引擎，记录所有 `hc` 调用并按文件控制定时任务会话的查询状态
    private func makeFakeHCEngine(
        root: URL,
        initialState: String = "idle",
        killDelaySeconds: String? = nil
    ) throws -> (engine: BotEngine, bot: Bot, logFile: URL, stateFile: URL) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logFile = root.appendingPathComponent("hc-calls.log")
        let stateFile = root.appendingPathComponent("sched-state.txt")
        try initialState.write(to: stateFile, atomically: true, encoding: .utf8)

        let killSleep = killDelaySeconds.map { "sleep \($0)\n" } ?? ""
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile.path)"
        case "$1" in
          kill)
            \(killSleep)echo "finished" > "\(stateFile.path)"
            exit 0
            ;;
          rm|interrupt)
            exit 0
            ;;
          get)
            STATE="$(cat "\(stateFile.path)" 2>/dev/null || echo finished)"
            if [ "$STATE" = "idle" ]; then
              echo '{"state":"live","status":{"state":"idle"}}'
            elif [ "$STATE" = "working" ]; then
              echo '{"state":"live","status":{"state":"working","msg":"Running"}}'
            else
              echo '{"state":"finished","exit_code":0}'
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
        engine.reloadFromStore()
        return (engine, bot, logFile, stateFile)
    }

    private func makeSchedule(_ id: String, botId: String, now: Date, sessionRuns: Int = 0, rotateRuns: Int? = nil) -> BotSchedule {
        BotSchedule(
            id: id,
            botId: botId,
            name: id,
            kind: .cron(expression: "* * * * *"),
            prompt: "执行 \(id)",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now.addingTimeInterval(-120),
            nextFireAt: now,
            sessionRotateRuns: rotateRuns,
            sessionRuns: sessionRuns
        )
    }

    /// 轮询等待假 hc 日志满足条件（高负载并发测试下避免固定 sleep 时序抖动）
    private func waitForCalls(_ logFile: URL, until predicate: (String) -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            if predicate(calls) { return calls }
            try await Task.sleep(for: .milliseconds(25))
        }
        return (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
    }

    @Test("同一 Bot 的两个独立任务各用一条会话：一个仍在执行不影响另一个触发")
    func isolatedSchedulesRunInParallel() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, _, _) = try makeFakeHCEngine(root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let busy = makeSchedule("sched-busy-0001", botId: bot.id, now: now)
        let free = makeSchedule("sched-free-0002", botId: bot.id, now: now)
        try engine.store.upsertSchedule(busy)
        try engine.store.upsertSchedule(free)
        engine.reloadFromStore()
        engine.scheduleSessionStatuses[busy.id] = BotRuntimeStatus(state: .working)

        engine.checkDueSchedules(now: now)

        #expect(engine.store.schedule(id: busy.id)?.fireCount == 0)
        #expect(engine.store.schedule(id: free.id)?.fireCount == 1)
        #expect(engine.scheduleSessionStatuses[free.id]?.activeScheduleId == free.id)
        let busyName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: busy.id)
        let freeName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: free.id)
        #expect(busyName != freeName)
    }

    @Test("跑满轮数后换新会话：会话代数 +1、轮数归 1、停掉旧会话并作废会话记录")
    func rotatesSessionAfterConfiguredRuns() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = makeSchedule("sched-rot-0001", botId: bot.id, now: now, sessionRuns: 3, rotateRuns: 3)
        try engine.store.upsertSchedule(schedule)
        let name = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id)
        try engine.store.recordAgentSession(terminal: name, conversationId: "old-conv")
        engine.reloadFromStore()
        let oldSessionId = bot.scheduleSession(for: schedule, hasConversation: false).effectiveSessionId

        engine.checkDueSchedules(now: now)

        let after = try #require(engine.store.schedule(id: schedule.id))
        #expect(after.sessionEpoch == 1)
        #expect(after.sessionRuns == 1)
        #expect(engine.store.loadAgentSessions()[name] == nil)
        #expect(bot.scheduleSession(for: after, hasConversation: false).effectiveSessionId != oldSessionId)
        let calls = try await waitForCalls(logFile) { $0.contains("kill \(name)") }
        #expect(calls.contains("kill \(name)"))
    }

    @Test("删除独立任务：停掉它的会话、清掉状态与会话记录；暂停只停会话、保留记录以便恢复")
    func deleteAndPauseStopOwnSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let deleted = makeSchedule("sched-del-0001", botId: bot.id, now: now.addingTimeInterval(60))
        let paused = makeSchedule("sched-pau-0002", botId: bot.id, now: now.addingTimeInterval(60))
        try engine.store.upsertSchedule(deleted)
        try engine.store.upsertSchedule(paused)
        let deletedName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: deleted.id)
        let pausedName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: paused.id)
        try engine.store.recordAgentSession(terminal: deletedName, conversationId: "c1")
        try engine.store.recordAgentSession(terminal: pausedName, conversationId: "c2")
        engine.reloadFromStore()
        engine.scheduleSessionStatuses[deleted.id] = BotRuntimeStatus(state: .idle)
        engine.scheduleSessionStatuses[paused.id] = BotRuntimeStatus(state: .idle)

        engine.deleteSchedule(deleted)
        engine.toggleScheduleEnabled(paused)

        #expect(engine.scheduleSessionStatuses[deleted.id] == nil)
        #expect(engine.scheduleSessionStatuses[paused.id] == nil)
        #expect(engine.store.loadAgentSessions()[deletedName] == nil)
        #expect(engine.store.loadAgentSessions()[pausedName] == "c2")
        let calls = try await waitForCalls(logFile) { $0.contains("kill \(deletedName)") && $0.contains("kill \(pausedName)") }
        #expect(calls.contains("kill \(deletedName)"))
        #expect(calls.contains("kill \(pausedName)"))
    }

    @Test("刷新状态时发现已暂停任务的会话仍空闲在线：自动回收且防重复触发")
    func refreshReclaimsIdleSessionOfPausedSchedule() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root, initialState: "idle", killDelaySeconds: "0.3")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var schedule = makeSchedule("sched-idle-0001", botId: bot.id, now: now)
        schedule.enabled = false
        schedule.nextFireAt = nil
        try engine.store.upsertSchedule(schedule)
        engine.reloadFromStore()
        let name = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id)

        await engine.refreshBotStates(terminalName: name)
        await engine.refreshBotStates(terminalName: name)

        #expect(engine.scheduleSessionStatuses[schedule.id] == nil)
        let calls = try await waitForCalls(logFile) { $0.contains("kill \(name)") }
        try await Task.sleep(for: .milliseconds(400))
        let killCount = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? calls)
            .split(separator: "\n").filter { $0 == "kill \(name)" }.count
        #expect(killCount == 1)
    }

    @Test("独立任务会话空闲满时限且下次触发还早：空闲回收但保留会话记录；高频任务不回收")
    func idleReclaimStopsLowFrequencyScheduleSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let daily = makeSchedule("sched-day-0001", botId: bot.id, now: now.addingTimeInterval(IdleReclaim.idleSeconds * 2))
        let minutely = makeSchedule("sched-min-0002", botId: bot.id, now: now.addingTimeInterval(30))
        try engine.store.upsertSchedule(daily)
        try engine.store.upsertSchedule(minutely)
        let dailyName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: daily.id)
        let minutelyName = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: minutely.id)
        try engine.store.recordAgentSession(terminal: dailyName, conversationId: "c1")
        engine.reloadFromStore()
        engine.hasLoadedInitialRuntimeStates = true
        let idleSince = now.addingTimeInterval(-IdleReclaim.idleSeconds - 1)
        engine.scheduleSessionStatuses[daily.id] = BotRuntimeStatus(state: .idle, statusSince: idleSince)
        engine.scheduleSessionStatuses[minutely.id] = BotRuntimeStatus(state: .idle, statusSince: idleSince)

        engine.reclaimIdleSessions(now: now)

        let calls = try await waitForCalls(logFile) { $0.contains("kill \(dailyName)") }
        #expect(calls.contains("kill \(dailyName)"))
        #expect(!calls.contains("kill \(minutelyName)"))
        #expect(engine.store.loadAgentSessions()[dailyName] == "c1")
    }
}
