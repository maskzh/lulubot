import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotServer

@MainActor
@Suite("定时任务独立会话自动回收")
struct ScheduleSessionCleanupTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 创建带假 `hc` 的引擎，记录所有 `hc` 调用并按文件控制 `-sched` 的查询状态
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

    @Test("删光 Bot 最后一个 isolated 定时任务后，自动停止空闲的 -sched 会话并清理状态与提示缓存")
    func deleteLastIsolatedScheduleStopsIdleScheduleSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root, initialState: "idle")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-last-isolated",
            botId: bot.id,
            name: "每日巡检",
            kind: .cron(expression: "0 9 * * *"),
            prompt: "巡检状态",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now,
            nextFireAt: now.addingTimeInterval(3600)
        )
        try engine.store.upsertSchedule(schedule)
        engine.reloadFromStore()
        engine.scheduleSessionStatuses[bot.id] = BotRuntimeStatus(state: .idle)
        let genBefore = engine.schedulePromptTracker.generation(for: bot.id, sessionMode: .isolated)
        engine.schedulePromptTracker.markDelivered(for: schedule, bot: bot, expectedGeneration: genBefore)

        engine.deleteSchedule(schedule)

        #expect(engine.scheduleSessionStatuses[bot.id] == nil)
        #expect(engine.schedulePromptTracker.generation(for: bot.id, sessionMode: .isolated) != genBefore)

        let schedName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            if calls.contains("kill \(schedName)") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        #expect(calls.contains("kill \(schedName)"))
    }

    @Test("仅暂停 Bot 的最后一个 isolated 定时任务时，不停止空闲的 -sched 会话以保留上下文")
    func pauseLastIsolatedScheduleKeepsIdleScheduleSession() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root, initialState: "idle")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let schedule = BotSchedule(
            id: "sched-pause-isolated",
            botId: bot.id,
            name: "每日巡检",
            kind: .cron(expression: "0 9 * * *"),
            prompt: "巡检状态",
            sessionMode: .isolated,
            enabled: true,
            createdAt: now,
            nextFireAt: now.addingTimeInterval(3600)
        )
        try engine.store.upsertSchedule(schedule)
        engine.reloadFromStore()
        engine.scheduleSessionStatuses[bot.id] = BotRuntimeStatus(state: .idle)

        engine.toggleScheduleEnabled(schedule)
        try await Task.sleep(for: .milliseconds(150))

        let schedName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        #expect(!calls.contains("kill \(schedName)"))
        #expect(engine.scheduleSessionStatuses[bot.id]?.state == .idle)
    }

    @Test("刷新状态时发现无 isolated 定时任务但 -sched 仍处于 idle，自动回收且防重复触发")
    func refreshBotStatesStopsOrphanIdleScheduleSessionOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let (engine, bot, logFile, _) = try makeFakeHCEngine(root: root, initialState: "idle", killDelaySeconds: "0.2")

        let schedName = Bot.scheduleSessionName(base: bot.herdrSessionName)
        // 连续刷新两次，模拟存量遗留进程在停机期间再次收到刷新事件
        await engine.refreshBotStates(terminalName: schedName)
        await engine.refreshBotStates(terminalName: schedName)

        #expect(engine.scheduleSessionStatuses[bot.id] == nil)

        let deadline = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < deadline {
            let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
            if calls.contains("kill \(schedName)") {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        // 等延迟的 kill 执行完再统计调用次数
        try await Task.sleep(for: .milliseconds(300))
        let calls = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        let killCount = calls.split(separator: "\n").filter { $0 == "kill \(schedName)" }.count
        #expect(killCount == 1)
    }
}
