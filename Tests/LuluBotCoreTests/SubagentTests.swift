@testable import LuluBotCore
import Foundation
import Testing

@Suite("编码子 Agent 编排（herdr-core）")
struct SubagentTests {
    @Test("工作段计时在空闲时冻结，下一轮从新起点开始")
    func elapsedPerWorkingPeriod() {
        func snapshot(_ state: BotRuntimeState, _ timestamp: Int, turn: Int, previous: SubagentTerminalInfo?) -> SubagentTerminalInfo {
            let since = Date(timeIntervalSince1970: Double(timestamp))
            var next = SubagentTerminalInfo(name: "sub-coder", agentId: "coder", cwd: "/tmp", isLive: true,
                status: BotRuntimeStatus(state: state, turn: turn, statusSince: since))
            next.elapsed = next.elapsed(after: previous, observedAt: since.addingTimeInterval(10))
            return next
        }
        let working = snapshot(.working, 100, turn: 0, previous: nil)
        let progress = snapshot(.working, 105, turn: 0, previous: working)
        #expect(progress.elapsed == working.elapsed)
        let idle = snapshot(.idle, 120, turn: 1, previous: progress)
        #expect(idle.elapsed == .stopped(seconds: 20))
        #expect(snapshot(.idle, 145, turn: 1, previous: idle).elapsed == idle.elapsed)
        let next = snapshot(.working, 160, turn: 1, previous: idle)
        #expect(next.elapsed == .working(since: Date(timeIntervalSince1970: 160)))
        #expect(snapshot(.blocked, 165, turn: 2, previous: next).elapsed == .stopped(seconds: 5))
        #expect(snapshot(.idle, 120, turn: 1, previous: nil).elapsed == nil)
        #expect(snapshot(.running, 120, turn: 1, previous: nil).elapsed == nil)
        #expect(snapshot(.idle, 200, turn: 3, previous: working).elapsed == nil)
        #expect(snapshot(.working, 180, turn: 2, previous: working).elapsed == .working(since: Date(timeIntervalSince1970: 180)))
    }

    @Test("标题连续变化时跳过状态刷新，状态事件和恢复快照仍触发刷新")
    func titleChangesSkipRefresh() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let fakeHC = root.appendingPathComponent("hc")
        let script = """
        #!/bin/sh
        echo '{"terminals":[],"seq":0}'
        for seq in 1 2 3 4 5 6 7; do
          echo '{"method":"event","params":{"terminal":"t1c","type":"title","data":{"title":"working"},"seq":'"$seq"'}}'
        done
        echo '{"method":"event","params":{"terminal":"t1c","type":"status"}}'
        echo '{"terminal":"sub-finish"}'
        """
        try script.write(to: fakeHC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHC.path)
        let runtime = HerdrCoreRuntime(bundledHCPath: nil, hcCandidatePaths: [fakeHC.path])
        let (events, continuation) = AsyncStream<String?>.makeStream()
        let (titles, titleContinuation) = AsyncStream<String>.makeStream()
        let subscription = runtime.followEvents(onEvent: { name in
            continuation.yield(name)
            if name == "sub-finish" {
                continuation.finish()
                titleContinuation.finish()
            }
        }, onTitle: { address, title in
            titleContinuation.yield("\(address):\(title ?? "")")
        })
        let process = try #require(subscription)
        process.waitUntilExit()
        var targets: [String?] = []
        for await target in events { targets.append(target) }
        #expect(targets == [nil, "t1c", "sub-finish"])
        var updates: [String] = []
        for await title in titles { updates.append(title) }
        #expect(updates == Array(repeating: "t1c:working", count: 7))
    }

    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-sub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("子 Agent 启动命令：不污染目标仓库 MCP，剥离主 Bot 会话 ID，按 Agent 类型追加信任参数")
    func subagentLaunchCommands() {
        let repo = "/tmp/my-repo"

        let claude = ExternalAgent.claudeCode.subagentLaunchCommand(cwd: repo)
        #expect(!claude.contains("--session-id"))
        #expect(!claude.contains("{bot_id}"))
        #expect(!claude.contains("--allowedTools"))
        #expect(claude.contains("--permission-mode"))
        #expect(claude.contains("auto"))

        let codex = ExternalAgent.codex.subagentLaunchCommand(cwd: repo)
        #expect(!codex.contains("--approve-for-me"))
        #expect(codex.contains { $0.contains("trust_level=\"trusted\"") })
        #expect(!codex.contains { $0.contains("mcp_servers.lulubot") })

        let agy = ExternalAgent.agy.subagentLaunchCommand(cwd: repo)
        #expect(agy.contains("--mode"))
        #expect(agy.contains("auto"))
        #expect(agy.contains("--settings"))
        #expect(agy.contains { $0.contains("trustedWorkspaces") && !$0.contains("lulubot") })
    }

    @Test("子 Agent 终端名严格符合 herdr 规范（1-32 字符，仅含 a-z 0-9 - _）")
    func subagentTerminalNaming() {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_")
        let names = [
            HerdrCoreRuntime.makeSubagentTerminalName(label: "修复滚动 Bug", randomSuffix: "a1b2"),
            HerdrCoreRuntime.makeSubagentTerminalName(label: "very-long-feature-branch-name-for-lulubot-ui-refactor", randomSuffix: "f9e0"),
            HerdrCoreRuntime.makeSubagentTerminalName(label: "v1.2.3/fix.ts", randomSuffix: "1234"),
            HerdrCoreRuntime.makeSubagentTerminalName(label: nil, randomSuffix: "abcd")
        ]
        for name in names {
            #expect(name.hasPrefix("sub-"))
            #expect(name.count >= 5 && name.count <= 32)
            #expect(name.unicodeScalars.allSatisfy { allowed.contains($0) })
        }
    }

    @Test("SubagentCoordinator 完整生命周期：start / list / wait(附输出) / send / interrupt / stop 与归属权隔离")
    func subagentLifecycleAndIsolation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let repoDir = root.appendingPathComponent("target-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)

        let fakeAgent = root.appendingPathComponent("fake-claude")
        try "#!/bin/sh\nexit 0\n".write(to: fakeAgent, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgent.path)

        let logFile = root.appendingPathComponent("hc.log")
        let fakeHC = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        echo "$@" >> "\(logFile.path)"
        cmd="$1"
        shift
        case "$cmd" in
          run)
            exit 0
            ;;
          get)
            name="$1"
            echo '{"state":"live","name":"'"$name"'","cwd":"\(repoDir.path)","labels":{"lulubot_agent":"custom-coder","lulubot_parent":"bot-lead"},"status":{"state":"done","msg":"tests passed"}}'
            ;;
          ls)
            echo '{"terminals":[{"address":"t9","name":"sub-fix-a1b2","agent":"custom-coder","cwd":"\(repoDir.path)","state":"live","status":"done","turn":2}]}'
            ;;
          wait)
            echo '{"reason":"done","name":"sub-fix-a1b2"}'
            ;;
          read)
            if [ -f "\(root.path)/accepted" ]; then cat "\(root.path)/accepted"; fi
            echo "All 35 tests passed."
            ;;
          send)
            if [ -f "\(root.path)/ready" ]; then
              echo "$2" > "\(root.path)/accepted"
            else
              touch "\(root.path)/ready"
            fi
            ;;
          interrupt|kill|rm)
            exit 0
            ;;
        esac
        """
        try script.write(to: fakeHC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHC.path)

        let store = BotStore(rootURL: root.appendingPathComponent("store", isDirectory: true))
        try store.bootstrap()
        let customAgent = ExternalAgent(
            id: "custom-coder",
            name: "Custom Coder",
            command: [fakeAgent.path, "--auto"],
            integration: .claudeCode
        )
        try store.saveAgents([customAgent])

        let lead = Bot(
            name: "Lead",
            agentId: customAgent.id,
            workspacePath: root.appendingPathComponent("ws-lead").path,
            herdrSessionName: "bot-lead",
            memoryNamespace: "bot-lead",
            isLead: true
        )
        try store.upsertBot(lead)

        let runtime = HerdrCoreRuntime(bundledHCPath: nil, hcCandidatePaths: [fakeHC.path])
        let coordinator = SubagentCoordinator(store: store, runtime: runtime, caller: lead)

        // 1. 不存在目录直接报错
        await #expect(throws: Error.self) {
            _ = try await coordinator.start(agentId: customAgent.id, cwd: root.appendingPathComponent("missing").path, task: "hi")
        }

        // 2. 启动子 Agent 并投递任务
        let started = try await coordinator.start(
            agentId: customAgent.id,
            cwd: repoDir.path,
            task: "实现功能并运行测试",
            name: "fix",
            randomSuffix: "a1b2"
        )
        #expect(started.contains("sub-fix-a1b2"))
        #expect(started.contains(repoDir.path))
        #expect(try String(contentsOf: root.appendingPathComponent("accepted"), encoding: .utf8) == "实现功能并运行测试\n")

        // 3. 列表与等待（自动附带尾部输出）
        let listed = await coordinator.list()
        #expect(listed.contains("sub-fix-a1b2"))
        #expect(!listed.contains("可用 Agent"))

        let waited = try await coordinator.wait(id: "sub-fix-a1b2", timeoutSeconds: 30, tailLines: 40)
        #expect(waited.contains("All 35 tests passed."))
        #expect(waited.contains("done"))

        // 4. 追问、读取、打断与清理
        _ = try await coordinator.send(id: "sub-fix-a1b2", message: "补充边界测试", force: true)
        let readOut = try await coordinator.read(id: "sub-fix-a1b2", lines: 50)
        #expect(readOut.contains("All 35 tests passed."))
        _ = try await coordinator.interrupt(id: "sub-fix-a1b2")
        _ = try await coordinator.stop(id: "sub-fix-a1b2")

        // 5. 越权操作不属于当前 Bot 的终端应被拒绝
        await #expect(throws: Error.self) {
            _ = try await coordinator.stop(id: "bot-other")
        }

        let log = try String(contentsOf: logFile, encoding: .utf8)
        #expect(log.contains("run --bg --name sub-fix-a1b2 --cwd \(repoDir.path) --parent bot-lead --no-notify"))
        #expect(log.contains("--label lulubot_kind=subagent"))
        #expect(log.contains("--label lulubot_parent=bot-lead"))
        #expect(log.contains("send --force sub-fix-a1b2 补充边界测试"))
        #expect(log.contains("interrupt --timeout 3 sub-fix-a1b2"))
        #expect(log.contains("kill sub-fix-a1b2"))
    }

    @Test("初始任务按 turn 确认快速完成，缺乏接收证据时有限补发", arguments: [true, false])
    func initialTaskAcknowledgement(advancesTurn: Bool) async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sends = root.appendingPathComponent("sends")
        let fakeHC = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        case "$1" in
          send) echo sent >> '\(sends.path)'; echo '{"turn":7}' ;;
          get)
            turn=7
            if [ -f '\(sends.path)' ]; then turn=\(advancesTurn ? 8 : 7); fi
            echo '{"state":"live","status":"idle","turn":'"$turn"'}' ;;
          read) echo '原先就显示的任务文本' ;;
        esac
        """
        try script.write(to: fakeHC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHC.path)
        let runtime = HerdrCoreRuntime(bundledHCPath: fakeHC.path, hcCandidatePaths: [])
        if advancesTurn {
            try await runtime.dispatchInitialTask(name: "sub-test", message: "任务文本", cwd: root.path)
        } else {
            await #expect(throws: RuntimeExecutionError.self) {
                try await runtime.dispatchInitialTask(name: "sub-test", message: "任务文本", cwd: root.path)
            }
        }
        #expect(try String(contentsOf: sends, encoding: .utf8).split(separator: "\n").count == (advancesTurn ? 1 : 3))
    }

    @Test("子 Agent 报错（如额度用尽）时汇报为出错，不当作已完成本轮")
    func subagentErrorIsReported() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = Data(#"{"state":"live","status":{"state":"error","msg":"usage limit reached"}}"#.utf8)
        let status = HerdrCoreRuntime.parseTerminalRecord(record)
        let lead = Bot(name: "Lead", agentId: "x", workspacePath: root.path, isLead: true)
        let coordinator = SubagentCoordinator(
            store: BotStore(rootURL: root),
            runtime: HerdrCoreRuntime(bundledHCPath: nil, hcCandidatePaths: []),
            caller: lead
        )
        let line = coordinator.formatSummaryLine(
            SubagentTerminalInfo(name: "sub-x", agentId: "codex", cwd: "/tmp", isLive: true, status: status)
        )
        #expect(line.contains("出错：usage limit reached"))
        #expect(!line.contains("已完成本轮"))
    }

    @Test("子 Agent 刚创建处于无报错 idle 时视为启动中，跑过首轮后再视为已完成")
    func subagentStartingIdleVsCompleted() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let lead = Bot(name: "Lead", agentId: "x", workspacePath: root.path, isLead: true)
        let coordinator = SubagentCoordinator(
            store: BotStore(rootURL: root),
            runtime: HerdrCoreRuntime(bundledHCPath: nil, hcCandidatePaths: []),
            caller: lead
        )

        // 刚创建 .idle（turn 为 nil 或 0 且无 elapsed）→ 启动中
        let freshNilTurn = SubagentTerminalInfo(
            name: "sub-fresh-nil", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle)
        )
        #expect(!freshNilTurn.hasCompletedAnyTurn)
        #expect(freshNilTurn.isStartingIdle)
        #expect(coordinator.formatSummaryLine(freshNilTurn).contains("启动中…"))
        #expect(!coordinator.formatSummaryLine(freshNilTurn).contains("已完成本轮"))

        let freshZeroTurn = SubagentTerminalInfo(
            name: "sub-fresh-zero", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle, turn: 0), turn: 0
        )
        #expect(!freshZeroTurn.hasCompletedAnyTurn)
        #expect(freshZeroTurn.isStartingIdle)
        #expect(coordinator.formatSummaryLine(freshZeroTurn).contains("启动中…"))

        // 跑过至少一轮（turn == 1 或 elapsed == .stopped(...)）→ 已完成
        let completedByStatusTurn = SubagentTerminalInfo(
            name: "sub-done-turn", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle, turn: 1)
        )
        #expect(completedByStatusTurn.hasCompletedAnyTurn)
        #expect(!completedByStatusTurn.isStartingIdle)
        #expect(coordinator.formatSummaryLine(completedByStatusTurn).contains("空闲（已完成本轮）"))

        let completedByTopTurn = SubagentTerminalInfo(
            name: "sub-done-top-turn", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle), turn: 1
        )
        #expect(completedByTopTurn.hasCompletedAnyTurn)
        #expect(!completedByTopTurn.isStartingIdle)

        var completedByElapsed = SubagentTerminalInfo(
            name: "sub-done-elapsed", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle, turn: 0)
        )
        completedByElapsed.elapsed = .stopped(seconds: 12)
        #expect(completedByElapsed.hasCompletedAnyTurn)
        #expect(!completedByElapsed.isStartingIdle)
        #expect(coordinator.formatSummaryLine(completedByElapsed).contains("空闲（已完成本轮）"))

        // 有 errorMessage 时不受启动中判断影响，保持原有错误展示
        let errored = SubagentTerminalInfo(
            name: "sub-err", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .idle, errorMessage: "rate limited")
        )
        #expect(!errored.hasCompletedAnyTurn)
        #expect(!errored.isStartingIdle)
        let errLine = coordinator.formatSummaryLine(errored)
        #expect(errLine.contains("出错：rate limited"))
        #expect(!errLine.contains("启动中…"))

        // 头像状态徽标映射：启动中显示处理中，带报错 idle 显示橙点，完成后保持空闲
        #expect(freshNilTurn.badgeState == .working)
        #expect(freshZeroTurn.badgeState == .working)
        #expect(errored.badgeState == .blocked)
        #expect(completedByStatusTurn.badgeState == .idle)
        #expect(completedByTopTurn.badgeState == .idle)
        #expect(completedByElapsed.badgeState == .idle)
        #expect(SubagentTerminalInfo(
            name: "sub-work", agentId: "codex", cwd: "/tmp", isLive: true,
            status: BotRuntimeStatus(state: .working)
        ).badgeState == .working)
        #expect(SubagentTerminalInfo(
            name: "sub-off", agentId: "codex", cwd: "/tmp", isLive: false,
            status: BotRuntimeStatus(state: .offline)
        ).badgeState == .offline)
    }

    @Test("初始任务投递期间画面持续变化时不提前放弃补发，下一轮补发成功后返回回执 turn")
    func initialTaskRetriesWhenScreenKeepsChanging() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sends = root.appendingPathComponent("sends")
        let reads = root.appendingPathComponent("reads")
        let fakeHC = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        case "$1" in
          send)
            n=$(wc -l < '\(sends.path)' 2>/dev/null || echo 0)
            n=$((n + 1))
            echo "$n" >> '\(sends.path)'
            echo '{"turn":'"$((n + 4))"'}' ;;
          get)
            n=$(wc -l < '\(sends.path)' 2>/dev/null || echo 0)
            if [ "$n" -ge 2 ]; then
              echo '{"state":"live","status":"working","turn":6}'
            else
              echo '{"state":"live","status":"idle","turn":5}'
            fi ;;
          read)
            r=$(wc -l < '\(reads.path)' 2>/dev/null || echo 0)
            r=$((r + 1))
            echo "$r" >> '\(reads.path)'
            # 每次采样画面都变化（模拟启动动画），且首轮不回显任务文本
            echo "loading frame $r" ;;
        esac
        """
        try script.write(to: fakeHC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHC.path)
        let runtime = HerdrCoreRuntime(bundledHCPath: fakeHC.path, hcCandidatePaths: [])
        let turn = try await runtime.dispatchInitialTask(name: "sub-spin", message: "任务文本", cwd: root.path)
        #expect(turn == 6)
        #expect(try String(contentsOf: sends, encoding: .utf8).split(separator: "\n").count == 2)
    }

    @Test("初始任务投递后 Agent 进入等待确认（blocked）即视为已接收，不报错也不补发")
    func initialTaskAcknowledgedByBlocked() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sends = root.appendingPathComponent("sends")
        let fakeHC = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        case "$1" in
          send) echo sent >> '\(sends.path)'; echo '{"turn":7}' ;;
          get)
            status=idle
            if [ -f '\(sends.path)' ]; then status=blocked; fi
            echo '{"state":"live","status":"'"$status"'","turn":7}' ;;
          read) echo '' ;;
        esac
        """
        try script.write(to: fakeHC, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHC.path)
        let runtime = HerdrCoreRuntime(bundledHCPath: fakeHC.path, hcCandidatePaths: [])
        try await runtime.dispatchInitialTask(name: "sub-test", message: "任务文本", cwd: root.path)
        #expect(try String(contentsOf: sends, encoding: .utf8).split(separator: "\n").count == 1)
    }

    @Test("重置会话上下文：轮换 sessionId 给外部 Agent 全新会话，同时保持 Bot.id 与记忆命名空间不变")
    func sessionIdRotationOnContextReset() {
        let helpers = LuluBotHelpers(mcpPath: "/tmp/lulubot-mcp", memoryPath: "/tmp/ai-memory")
        var bot = Bot(
            id: "bot-uuid-original",
            name: "Dev",
            agentId: "claude-code",
            workspacePath: "/tmp/dev-bot",
            hasConversation: true
        )
        let before = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers)
        #expect(before.contains("--resume"))
        #expect(before.contains("bot-uuid-original"))

        // 模拟重置上下文
        bot.sessionId = "session-uuid-fresh"
        bot.hasConversation = false
        let after = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers)
        #expect(after.contains("--session-id"))
        #expect(after.contains("session-uuid-fresh"))
        #expect(!after.contains("bot-uuid-original"))
        #expect(bot.id == "bot-uuid-original")
        #expect(bot.memoryNamespace == "bot-dev")
    }

    @Test("herdr 遥测解析：提取 turn、title、progress、status_ms、foreground 子命令与退出码诊断")
    func herdrTelemetryParsing() {
        let runningJSON = Data(#"""
        {
          "state": "live",
          "turn": 26,
          "title": "重构通知中心",
          "created_ms": 1795800000000,
          "status_ms": 1795800050000,
          "status": { "state": "working", "msg": "Compacting conversation", "progress": 65 },
          "foreground": { "pid": 1234, "name": "swift", "argv": ["/usr/bin/swift", "test", "--filter", "Subagent"], "cwd": "/repo/sub" }
        }
        """#.utf8)
        let running = HerdrCoreRuntime.parseTerminalRecord(runningJSON)
        #expect(running.state == .working)
        #expect(running.turn == 26)
        #expect(running.title == "重构通知中心")
        #expect(running.progress == 65)
        #expect(running.statusSince != nil)
        #expect(running.createdAt != nil)
        #expect(running.foregroundCommand == "swift test --filter Subagent")
        #expect(running.foregroundCwd == "/repo/sub")

        // Agent 自身进程被过滤，不误报为子命令（含 agy wrapper 实际 exec 的 antigravity 主进程）
        let agentOnlyJSON = Data(#"""
        {
          "state": "live",
          "foreground": { "pid": 99, "name": "claude", "argv": ["/opt/homebrew/bin/claude", "--resume", "abc"], "cwd": "/repo" }
        }
        """#.utf8)
        let agentOnly = HerdrCoreRuntime.parseTerminalRecord(agentOnlyJSON)
        #expect(agentOnly.state == .running)
        #expect(agentOnly.foregroundCommand == nil)

        let agyMainProcessJSON = Data(#"""
        {
          "state": "live",
          "status": { "state": "working" },
          "foreground": {
            "pid": 100,
            "name": "antigravity",
            "argv": ["/opt/homebrew/Caskroom/antigravity-cli/1.5.16/antigravity", "--mode", "auto", "--settings", "{}"],
            "cwd": "/Users/test/.lulubot/bots/xin-bot"
          }
        }
        """#.utf8)
        let agyMain = HerdrCoreRuntime.parseTerminalRecord(agyMainProcessJSON)
        #expect(agyMain.state == .working)
        #expect(agyMain.foregroundCommand == nil)

        let agyNameFallbackJSON = Data(#"""
        {
          "state": "live",
          "foreground": { "pid": 101, "name": "antigravity-cli", "cwd": "/repo" }
        }
        """#.utf8)
        #expect(HerdrCoreRuntime.parseTerminalRecord(agyNameFallbackJSON).foregroundCommand == nil)

        // 异常退出携带 exitCode 与 exitReason
        let failedJSON = Data(#"""
        {
          "state": "finished",
          "exit_code": 137,
          "reason": "killed",
          "turn": 4
        }
        """#.utf8)
        let failed = HerdrCoreRuntime.parseTerminalRecord(failedJSON)
        #expect(failed.state == .offline)
        #expect(failed.exitCode == 137)
        #expect(failed.exitReason == "killed")
        #expect(failed.turn == 4)
    }
}
