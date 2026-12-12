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

        /// 等到 hc 调用日志里出现指定内容（最多 3 秒）
        func waitForCall(_ needle: String) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while ContinuousClock.now < deadline, !calls.contains(needle) {
                try await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    /// 假 `hc`：记录所有调用；`get` 按状态文件返回（idle / working / blocked / finished）；
    /// `kill` 时执行 onKill 脚本片段（模拟旧会话退出时钩子写回），再把状态改为 finished
    private func makeFixture(root: URL, agentId: String = "codex", onKill: String = "") throws -> Fixture {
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
          get)
            STATE="$(cat "\(stateFile.path)" 2>/dev/null || echo finished)"
            if [ "$STATE" = "finished" ]; then
              echo '{"state":"finished","exit_code":0}'
            else
              echo "{\\"state\\":\\"live\\",\\"status\\":{\\"state\\":\\"$STATE\\"},\\"status_ms\\":1000}"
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
        let bot = try dispatcher.createBot(name: "Lulu", summary: nil, agentId: agentId, instructions: nil)
        engine.reloadFromStore()
        return Fixture(engine: engine, bot: bot, logFile: logFile, stateFile: stateFile)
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
}
