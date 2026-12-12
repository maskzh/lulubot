import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotServer

/// 用假 `hc` 驱动的 Bot 主会话生命周期测试（新话题、空闲回收）
@MainActor
@Suite("Bot 主会话生命周期")
struct SessionLifecycleTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    struct Fixture {
        let engine: BotEngine
        let bot: Bot
        let logFile: URL
        let stateFile: URL

        var calls: String { (try? String(contentsOf: logFile, encoding: .utf8)) ?? "" }

        /// 等到 hc 调用日志里出现指定内容（最多 10 秒，完整测试并行时进程启动较慢）
        func waitForCall(_ needle: String) async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while ContinuousClock.now < deadline, !calls.contains(needle) {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    /// 假 `hc`：记录所有调用；`get` 按状态文件返回（idle / working / blocked / finished）；
    /// `kill` 时执行 onKill 脚本片段（模拟旧会话退出时钩子写回），再把状态改为 finished
    private func makeFixture(root: URL, agentId: String = "codex", onKill: String = "") throws -> Fixture {
        let agents = [Self.fakeClaude]
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let logFile = root.appendingPathComponent("hc-calls.log")
        let stateFile = root.appendingPathComponent("state.txt")
        try "idle".write(to: stateFile, atomically: true, encoding: .utf8)
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile.path)"
        case "$1" in
          kill)
            \(onKill)
            echo "finished" > "\(stateFile.path)"
            exit 0
            ;;
          run)
            echo "idle" > "\(stateFile.path)"
            echo '{}'
            exit 0
            ;;
          send)
            echo '{"turn":1}'
            exit 0
            ;;
          get)
            STATE="$(cat "\(stateFile.path)" 2>/dev/null || echo finished)"
            if [ "$STATE" = "finished" ]; then
              echo '{"state":"finished","exit_code":0}'
            else
              echo "{\\"state\\":\\"live\\",\\"status\\":{\\"state\\":\\"$STATE\\"},\\"status_ms\\":1000,\\"turn\\":2}"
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
        try store.saveAgents(store.loadAgents() + agents)
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []),
            helpers: helpers
        )
        let engine = BotEngine(store: store, dispatcher: dispatcher)
        let bot = try dispatcher.createBot(name: "Lulu", summary: nil, agentId: agentId, instructions: nil)
        engine.reloadFromStore()
        return Fixture(engine: engine, bot: bot, logFile: logFile, stateFile: stateFile)
    }

    /// 按 Claude Code 方式接入的假 Agent（命令用系统自带的 /bin/sh，保证「已安装」）
    static let fakeClaude = ExternalAgent(
        id: "fake-claude",
        name: "Fake Claude",
        command: ["/bin/sh", "--session-id", "{bot_id}"],
        resumeCommand: ["/bin/sh", "--resume", "{bot_id}"],
        integration: .claudeCode
    )

    /// 让引擎认为主会话已空闲很久
    private func markLongIdle(_ fixture: Fixture) {
        fixture.engine.hasLoadedInitialRuntimeStates = true
        fixture.engine.botStatuses[fixture.bot.id] = BotRuntimeStatus(
            state: .idle,
            statusSince: Date(timeIntervalSince1970: 1)
        )
    }

    private func tempRoot() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    @Test("新话题：旧会话退出时钩子写回的旧会话 id 也被清掉，下次不会恢复旧会话")
    func resetClearsSessionRecordedWhileStopping() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsFile = root.appendingPathComponent("home/state/agent-sessions.json")
        // 旧 Agent 退出过程中钩子仍在上报，把旧会话 id 写回记录（$2 为被 kill 的终端名）
        let fixture = try makeFixture(root: root, onKill: "echo \"{\\\"$2\\\":\\\"old-conv\\\"}\" > \"\(sessionsFile.path)\"")
        let name = fixture.bot.herdrSessionName
        try fixture.engine.store.recordAgentSession(terminal: name, conversationId: "old-conv")

        fixture.engine.resetBotContext(fixture.bot)
        try await fixture.waitForCall("rm \(name)")
        try await Task.sleep(for: .milliseconds(100))

        #expect(fixture.engine.store.loadAgentSessions()[name] == nil)
    }

    @Test("空闲满时限的主会话被回收：只结束终端，会话 id 与 hasConversation 原样保留")
    func reclaimStopsIdleMainSession() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFixture(root: root)
        let name = fixture.bot.herdrSessionName
        var bot = fixture.bot
        bot.hasConversation = true
        try fixture.engine.store.upsertBot(bot)
        try fixture.engine.store.recordAgentSession(terminal: name, conversationId: "conv-current")
        fixture.engine.reloadFromStore()
        // status_ms 与引擎缓存一致（1000 毫秒 = 1 秒）
        markLongIdle(fixture)

        fixture.engine.reclaimIdleSessions()
        try await fixture.waitForCall("rm \(name)")

        #expect(fixture.calls.contains("kill \(name)"))
        #expect(fixture.engine.store.loadAgentSessions()[name] == "conv-current")
        #expect(fixture.engine.store.loadBots().first { $0.id == bot.id }?.hasConversation == true)
    }

    @Test("有进行中任务的主会话不回收")
    func reclaimSkipsBusyMainSession() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFixture(root: root)
        let task = DispatchTask(botId: fixture.bot.id, botName: fixture.bot.name, prompt: "hi", inboxDirPath: root.path, status: .running)
        try fixture.engine.store.upsertTask(task)
        fixture.engine.reloadFromStore()
        markLongIdle(fixture)

        fixture.engine.reclaimIdleSessions()
        try await Task.sleep(for: .milliseconds(300))

        #expect(!fixture.calls.contains("kill"))
    }

    @Test("回收后再有消息：按记下的会话 id 恢复；开启新话题后则全新启动，不恢复旧会话")
    func relaunchAfterReclaimResumesCurrentTopic() async throws {
        let root = tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = try makeFixture(root: root, agentId: Self.fakeClaude.id)
        let name = fixture.bot.herdrSessionName
        var bot = fixture.bot
        bot.hasConversation = true
        try fixture.engine.store.upsertBot(bot)
        try fixture.engine.store.recordAgentSession(terminal: name, conversationId: "conv-current")
        fixture.engine.reloadFromStore()
        markLongIdle(fixture)

        fixture.engine.reclaimIdleSessions()
        try await fixture.waitForCall("rm \(name)")
        try await Task.sleep(for: .milliseconds(100))
        try await fixture.engine.dispatcher.deliverDirectMessage("hi", to: bot)
        let resumeRun = fixture.calls.split(separator: "\n").last { $0.hasPrefix("run ") }.map(String.init) ?? ""
        #expect(resumeRun.contains("--resume conv-current"))

        fixture.engine.resetBotContext(bot)
        try await Task.sleep(for: .milliseconds(300))
        let reset = try #require(fixture.engine.store.loadBots().first { $0.id == bot.id })
        try await fixture.engine.dispatcher.deliverDirectMessage("hi", to: reset)
        let freshRun = fixture.calls.split(separator: "\n").last { $0.hasPrefix("run ") }.map(String.init) ?? ""
        #expect(freshRun.contains("--session-id \(reset.effectiveSessionId)"))
        #expect(!freshRun.contains("--resume"))
    }
}
