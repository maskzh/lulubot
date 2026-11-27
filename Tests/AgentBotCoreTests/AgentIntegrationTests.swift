import Foundation
import Testing
@testable import AgentBotCore

@Suite("外部 Agent、herdr 运行时与 Bot 协作")
struct AgentIntegrationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentbot-agent-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 记录调用的假 hc：run 后 get 返回 idle；send 命中 blocked 文件时报 blocked
    private func makeFakeHC(in dir: URL) throws -> (hc: URL, log: URL) {
        let log = dir.appendingPathComponent("hc.log")
        let started = dir.appendingPathComponent("started")
        let blocked = dir.appendingPathComponent("blocked")
        let hc = dir.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s|%s\\n' "$HC_SESSION" "$*" >> '\(log.path)'
        case "$1" in
          run) touch '\(started.path)' ;;
          keys)
            if [ -s '\(dir.path)/starting' ]; then
              n=$(cat '\(dir.path)/starting'); echo $((n - 1)) > '\(dir.path)/starting'
              if [ "$n" -gt 0 ]; then
                echo '{"error":{"kind":"unavailable","message":"t1 is still starting: its output has not settled"}}' >&2; exit 5
              fi
            fi
            touch '\(dir.path)/keyed' ;;
          get)
            if [ -f '\(started.path)' ] && [ -s '\(dir.path)/unreported' ] && [ "$(cat '\(dir.path)/unreported')" -gt 0 ]; then
              n=$(cat '\(dir.path)/unreported'); echo $((n - 1)) > '\(dir.path)/unreported'
              echo '{"name":"t","state":"live","status":null}'
            elif [ -f '\(started.path)' ] && [ -f '\(dir.path)/trust' ] && [ ! -f '\(dir.path)/keyed' ]; then
              echo '{"name":"t","state":"live","status":{"state":"blocked","kind":"permission","msg":"trust this folder","app":"claude-code"}}'
            elif [ -f '\(started.path)' ]; then
              echo '{"name":"t","state":"live","status":{"state":"idle","app":"x"}}'
            else
              echo 'no such terminal' >&2; exit 1
            fi ;;
          send)
            if [ -s '\(dir.path)/starting' ]; then
              n=$(cat '\(dir.path)/starting'); echo $((n - 1)) > '\(dir.path)/starting'
              if [ "$n" -gt 0 ]; then
                echo '{"error":{"kind":"unavailable","message":"t1 is still starting: its output has not settled"}}' >&2; exit 5
              fi
            fi
            if [ -f '\(blocked.path)' ] && [ "$2" != "--force" ]; then
              echo '{"error":{"kind":"blocked","message":"t1 is blocked (question)"}}' >&2; exit 9
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)
        return (hc, log)
    }

    private func logLines(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private let helpers = AgentBotHelpers(mcpPath: "/Apps/AgentBot.app/Contents/MacOS/agentbot-mcp", memoryPath: "/Apps/ai-memory")

    // MARK: - 启动命令

    @Test("启动命令：首次与恢复模板、{bot_id} 替换、按接入方式追加信任参数")
    func launchCommands() {
        var bot = Bot(id: "b1", name: "A", agentId: "codex", workspacePath: "/ws/a")
        let codex = ExternalAgent(id: "codex", name: "Codex", command: ["/bin/codex", "--approve-for-me"],
                                  resumeCommand: ["/bin/codex", "resume", "--last"], integration: .codex)
        let codexArgs = codex.launchCommand(for: bot, helpers: helpers, environment: [:])
        // 配置目录始终显式指定：未配置时清除继承的环境变量，Agent 与 AgentBot 看到的配置位置一致
        #expect(Array(codexArgs.prefix(7)) == ["/usr/bin/env", "-u", "CODEX_HOME", "/bin/codex", "--approve-for-me", "-c", "projects.\"/ws/a\".trust_level=\"trusted\""])
        // Codex 不读工作区 MCP 配置：agentbot 与 memory 通过 -c 传入，并带上 Bot 身份
        #expect(codexArgs.contains("mcp_servers.agentbot.command=\"\(helpers.mcpPath)\""))
        #expect(codexArgs.contains("mcp_servers.memory.args=[\"memory\"]"))
        #expect(codexArgs.contains("mcp_servers.agentbot.env={AGENTBOT_BOT_ID=\"b1\"}"))
        #expect(codexArgs.contains("mcp_servers.agentbot.tool_timeout_sec=1800"))
        bot.hasConversation = true
        #expect(Array(codex.launchCommand(for: bot, helpers: helpers, environment: [:]).prefix(6)) == ["/usr/bin/env", "-u", "CODEX_HOME", "/bin/codex", "resume", "--last"])

        let claude = ExternalAgent(id: "c", name: "C", command: ["/bin/claude", "--session-id", "{bot_id}"],
                                   resumeCommand: ["/bin/claude", "--resume", "{bot_id}"], integration: .claudeCode)
        // AgentBot 自己的 MCP 工具预先放行，reply 不会停在确认弹窗
        // 提问统一走 ask_user：禁用自带提问工具，并放宽 MCP 调用超时
        let claudeAllow = ["--allowedTools", "mcp__agentbot", "mcp__memory", "--disallowedTools", "AskUserQuestion"]
        let claudeTimeout = "MCP_TOOL_TIMEOUT=1800000"
        #expect(claude.launchCommand(for: bot, helpers: helpers, environment: [:]) == ["/usr/bin/env", "-u", "CLAUDE_CONFIG_DIR", claudeTimeout, "/bin/claude", "--resume", "b1"] + claudeAllow)
        bot.hasConversation = false
        #expect(claude.launchCommand(for: bot, helpers: helpers, environment: [:]) == ["/usr/bin/env", "-u", "CLAUDE_CONFIG_DIR", claudeTimeout, "/bin/claude", "--session-id", "b1"] + claudeAllow)

        // App 自身环境里的配置目录（如用户在 shell 中设置 CLAUDE_CONFIG_DIR）同样显式传入
        let fromEnv = claude.launchCommand(for: bot, helpers: helpers, environment: ["CLAUDE_CONFIG_DIR": "/env/claude"])
        #expect(fromEnv.prefix(2) == ["/usr/bin/env", "CLAUDE_CONFIG_DIR=/env/claude"])

        // 设置中覆盖的配置目录优先
        var custom = claude
        custom.configDir = "/cfg/claude"
        #expect(custom.launchCommand(for: bot, helpers: helpers, environment: ["CLAUDE_CONFIG_DIR": "/env/claude"]) == ["/usr/bin/env", "CLAUDE_CONFIG_DIR=/cfg/claude", claudeTimeout, "/bin/claude", "--session-id", "b1"] + claudeAllow)

        let agy = ExternalAgent(id: "agy", name: "agy", command: ["/bin/agy", "--mode", "auto"], integration: .agy)
        let args = agy.launchCommand(for: bot, helpers: helpers, environment: [:])
        #expect(args[args.count - 2] == "--settings")
        #expect(args.last == #"{"permissions":{"allow":["mcp(agentbot_agentbot/*)","mcp(agentbot_memory/*)"]},"trustedWorkspaces":["/ws/a"]}"#)
    }

    @Test("内置 Agent 默认使用 auto 权限模式，入口命令可被用户配置覆盖")
    func agentOverrides() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        #expect(store.loadAgents().map(\.id) == ["claude-code", "codex", "agy"])
        #expect(ExternalAgent.claudeCode.command.contains("auto"))
        #expect(ExternalAgent.codex.command.contains("--approve-for-me"))
        #expect(ExternalAgent.agy.command.contains("auto"))

        var codex = ExternalAgent.codex
        codex.command = ["/opt/codex-nightly", "--approve-for-me"]
        codex.configDir = "~/.codex-work"
        try store.saveAgents(store.loadAgents().map { $0.id == codex.id ? codex : $0 })
        let loaded = store.loadAgents()
        #expect(loaded.first { $0.id == "codex" } == codex)
        #expect(loaded.first { $0.id == "claude-code" } == .claudeCode)
        // 未改动的内置 Agent 不落盘
        let saved = try JSONDecoder().decode([ExternalAgent].self, from: Data(contentsOf: store.agentsFileURL))
        #expect(saved.map(\.id) == ["codex"])
    }

    // MARK: - MCP 与信任注入

    @Test("Claude Code 接入：MCP 与启用设置都写在 Bot 工作区，不改动 Agent 自己的配置")
    func claudeInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "C", agentId: "c", workspacePath: ws.path)
        var agent = ExternalAgent.claudeCode
        agent.configDir = root.appendingPathComponent("claude-cfg").path
        let userState = URL(fileURLWithPath: agent.configDir!).appendingPathComponent(".claude.json")
        try FileManager.default.createDirectory(atPath: agent.configDir!, withIntermediateDirectories: true)
        let original = Data(#"{"theme":"dark","projects":{"/other":{"x":1}}}"#.utf8)
        try original.write(to: userState)

        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".mcp.json"))) as? [String: Any]
        let servers = mcp?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["agentbot"]?["command"] as? String == helpers.mcpPath)
        #expect((servers?["memory"]?["env"] as? [String: String])?["AGENTBOT_BOT_ID"] == bot.id)
        let local = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".claude/settings.local.json"))) as? [String: Any]
        #expect(local?["enableAllProjectMcpServers"] as? Bool == true)
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent("CLAUDE.md").path))
        // 用户的 Claude 配置原样不动
        #expect(try Data(contentsOf: userState) == original)

        // 临时目录位于 /var → /private/var 符号链接下，Agent 按真实路径判断信任
        let realPath = "/private" + ws.path
        #expect(ws.path.hasPrefix("/var/"))
        #expect(ExternalAgent.codex.trustArguments(workspace: ws.path).contains("projects.\"\(realPath)\".trust_level=\"trusted\""))
    }

    @Test("agy 接入：插件安装在 Bot 工作区（.agents/plugins），带上 Bot 身份，不改动 agy 配置目录")
    func agyInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ExternalAgent.agy
        agent.configDir = root.appendingPathComponent("gemini").path
        let bot = Bot(name: "G", agentId: "agy", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let plugin = root.appendingPathComponent("ws/.agents/plugins/agentbot")
        #expect(FileManager.default.fileExists(atPath: plugin.appendingPathComponent("plugin.json").path))
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("mcp_config.json"))) as? [String: Any]
        let servers = config?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["agentbot"]?["args"] as? [String] == ["serve"])
        #expect((servers?["agentbot"]?["env"] as? [String: String])?["AGENTBOT_BOT_ID"] == bot.id)
        #expect(!FileManager.default.fileExists(atPath: agent.configDir!))
    }

    @Test("指令块：只有 lead 带管理说明，并写明 memory namespace")
    func instructionsBlock() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let plain = ExternalAgent(id: "p", name: "P", command: ["true"], integration: .codex)
        let lead = Bot(name: "Lead", agentId: "p", workspacePath: root.appendingPathComponent("lead").path, isLead: true)
        let member = Bot(name: "Member", agentId: "p", workspacePath: root.appendingPathComponent("m").path)
        for bot in [lead, member] {
            try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: plain, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        }
        let leadText = try String(contentsOfFile: lead.workspacePath + "/AGENTS.md", encoding: .utf8)
        let memberText = try String(contentsOfFile: member.workspacePath + "/AGENTS.md", encoding: .utf8)
        #expect(leadText.contains("create_bot"))
        #expect(!memberText.contains("create_bot"))
        #expect(memberText.contains(member.memoryNamespace))

        try WorkspaceProvisioner.writeCustomInstructions("你是代码审查员", for: member, agent: plain)
        #expect(WorkspaceProvisioner.customInstructions(for: member, agent: plain) == "你是代码审查员")
        #expect(try String(contentsOfFile: member.workspacePath + "/AGENTS.md", encoding: .utf8).contains("agentbot:begin"))
    }

    // MARK: - herdr 状态与交互

    @Test("解析 herdr 终端记录：工作说明、提问与授权、未上报状态、已结束")
    func terminalRecordParsing() {
        func parse(_ json: String) -> BotRuntimeStatus {
            HerdrCoreRuntime.parseTerminalRecord(Data(json.utf8))
        }
        #expect(parse(#"{"state":"live","status":{"state":"working","msg":"Running tests"}}"#) == BotRuntimeStatus(state: .working, message: "Running tests"))
        let question = parse(#"{"state":"live","status":{"state":"blocked","kind":"question","msg":"用哪个分支？"}}"#)
        #expect(question.state == .blocked)
        #expect(question.blocked == BotBlockedPrompt(kind: .question, message: "用哪个分支？"))
        #expect(parse(#"{"state":"live","status":{"state":"blocked"}}"#).blocked?.kind == .unknown)
        #expect(parse(#"{"state":"live","status":{"state":"done"}}"#).state == .idle)
        #expect(parse(#"{"state":"live","status":null}"#).state == .running)
        #expect(parse(#"{"state":"finished","status":null}"#).state == .offline)
        #expect(parse("not json").state == .offline)
    }

    @Test("运行时：启动前清理同名终端、Agent 阻塞时投递报错、回答使用 send --force")
    func runtimeCommands() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "X", agentId: "p", workspacePath: root.path, herdrSessionName: "bot-x")
        let session = HerdrCoreRuntime.coreSessionName

        try await runtime.ensureSession(for: bot, command: ["/bin/agent", "--mode", "auto"])
        try await runtime.ensureSession(for: bot, command: ["/bin/agent", "--mode", "auto"])
        #expect(logLines(log).filter { $0.contains("|run ") }.count == 1)
        #expect(logLines(log).contains("\(session)|rm bot-x"))
        #expect(logLines(log).contains("\(session)|run --bg --name bot-x --cwd \(root.path) --no-parent --label agentbot=1 -- /bin/agent --mode auto"))

        try Data().write(to: root.appendingPathComponent("blocked"))
        await #expect(throws: RuntimeExecutionError.self) {
            try await runtime.dispatch(to: bot, message: "hi")
        }
        try runtime.answer(bot: bot, text: "main")
        try runtime.pressKeys(bot: bot, keys: ["enter"])
        #expect(logLines(log).contains("\(session)|send --force bot-x main"))
        #expect(logLines(log).contains("\(session)|keys bot-x enter"))
    }

    @Test("herdr-core 更新后守护进程版本不一致时自动 server restart 并重试")
    func runtimeRestartsOnBuildMismatch() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let restarted = root.appendingPathComponent("restarted")
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          server) touch '\(restarted.path)' ;;
          keys)
            if [ ! -f '\(restarted.path)' ]; then
              echo 'no holder: holder build 1 is not current for core build 2' >&2; exit 5
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        try runtime.pressKeys(bot: Bot(name: "X", agentId: "p", workspacePath: root.path), keys: ["esc"])
        #expect(logLines(log).filter { $0.hasPrefix("keys ") }.count == 2)
        #expect(logLines(log).contains("server restart"))
    }

    // MARK: - Lead 与协作工具

    @Test("没有 lead 时最早创建的 Bot 成为 lead，lead 唯一")
    func leadElection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let old = Bot(name: "Old", agentId: "p", workspacePath: "/a", createdAt: Date(timeIntervalSince1970: 1))
        let new = Bot(name: "New", agentId: "p", workspacePath: "/b", createdAt: Date(timeIntervalSince1970: 2))
        try store.saveBots([new, old])
        #expect(try store.ensureLead())
        #expect(store.loadBots().filter(\.isLead).map(\.name) == ["Old"])
        #expect(try !store.ensureLead())
        try store.setLead(botId: new.id)
        #expect(store.loadBots().filter(\.isLead).map(\.name) == ["New"])
    }

    @Test("协作工具：非 lead 不能管理 Bot；lead 可创建；send_message 记录发起方并经 herdr 投递；reply 只能回传自己的任务")
    func collaboration() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)

        var lead = try dispatcher.createBot(name: "Lead", summary: nil, agentId: "plain", instructions: nil)
        try store.setLead(botId: lead.id)
        lead.isLead = true
        let member = try dispatcher.createBot(name: "Member", summary: "写代码", agentId: "plain", instructions: "你是程序员")

        #expect(throws: BotCollaboration.Failure.self) {
            try BotCollaboration(dispatcher: dispatcher, caller: member).createBot(name: "Y", summary: nil, agentId: "plain", instructions: nil)
        }
        let leadTools = BotCollaboration(dispatcher: dispatcher, caller: lead)
        _ = try leadTools.createBot(name: "Writer", summary: "润色", agentId: "plain", instructions: "保持作者语气")
        let writer = try #require(store.loadBots().first { $0.name == "Writer" })
        #expect(FileManager.default.fileExists(atPath: writer.workspacePath))
        #expect(WorkspaceProvisioner.customInstructions(for: writer, agent: plain) == "保持作者语气")
        #expect(throws: BotCollaboration.Failure.self) { try leadTools.deleteBot(name: "Lead") }

        let reply = try await BotCollaboration(dispatcher: dispatcher, caller: member).sendMessage(to: "writer", message: "帮我润色 README")
        #expect(reply.contains("Writer"))
        let task = try #require(store.loadTasks().first { $0.botId == writer.id })
        #expect(task.fromBotId == member.id)
        #expect(task.status == .running)
        #expect(logLines(log).contains { $0.contains("|send \(writer.herdrSessionName) [agentbot-inbox task=\(task.id)]") })
        #expect(store.loadBots().first { $0.id == writer.id }?.hasConversation == true)

        #expect(throws: BotCollaboration.Failure.self) {
            try BotCollaboration(dispatcher: dispatcher, caller: member).reply(taskId: task.id, text: "x")
        }
        _ = try BotCollaboration(dispatcher: dispatcher, caller: writer).reply(taskId: task.id, text: "已润色")
        #expect(try String(contentsOfFile: task.resultFilePath, encoding: .utf8) == "已润色")
    }

    @Test("Claude 启动时上报「信任此目录」：运行时代为确认（不改用户配置），确认后继续等待就绪")
    func autoAcceptsStartupTrustPrompt() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        FileManager.default.createFile(atPath: root.appendingPathComponent("trust").path, contents: nil)
        // 提示刚出现时终端输出尚未稳定，herdr 会拒绝按键
        try "5".write(to: root.appendingPathComponent("starting"), atomically: true, encoding: .utf8)
        // 启动后先有几次尚未上报状态
        try "3".write(to: root.appendingPathComponent("unreported"), atomically: true, encoding: .utf8)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "C", agentId: "claude-code", workspacePath: root.path)

        try await runtime.ensureSession(for: bot, command: ["/bin/claude"], trustPrompt: ExternalAgent.claudeCode.startupTrustPrompt)
        #expect(logLines(log).contains { $0.hasSuffix("|keys bot-c down enter") })
        #expect(await runtime.queryStatus(for: bot).state == .idle)
    }

    @Test("herdr 报错展示给用户时只保留可读信息，不暴露完整命令")
    func readableRuntimeErrors() {
        let finished = RuntimeExecutionError.commandFailed("/x/herdr-core send bot-a [agentbot-inbox task=1] 很长的消息", 11,
                                                           #"{"error":{"hint":"hc read t1b","kind":"finished","message":"t1b has finished"}}"#)
        #expect(finished.errorDescription == "Agent 已退出，请重试")
        let other = RuntimeExecutionError.commandFailed("/A/Herdr Core.app/Contents/MacOS/herdr-core run --bg --name bot-a", 6,
                                                        #"{"error":{"kind":"invalid_params","message":"bad name"}}"#)
        #expect(other.errorDescription == "herdr run 失败：bad name")
        let plain = RuntimeExecutionError.commandFailed("/x/herdr-core get bot-a", 1, "no such terminal\n")
        #expect(plain.errorDescription == "herdr get 失败：no such terminal")
    }

    @Test("恢复会话失败（会话记录已不存在，Agent 立即退出）时改为全新启动并投递")
    func resumeFailureFallsBackToFreshStart() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let hc = root.appendingPathComponent("fake-hc")
        // 带 --resume 启动的终端立即结束，其余正常
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          run) case "$*" in *--resume*) echo finished > '\(root.path)/state' ;; *) echo live > '\(root.path)/state' ;; esac ;;
          get)
            [ -f '\(root.path)/state' ] || { echo 'no such terminal' >&2; exit 1; }
            if [ "$(cat '\(root.path)/state')" = live ]; then echo '{"state":"live","status":{"state":"idle","app":"x"}}'; else echo '{"state":"finished"}'; fi ;;
          send) [ "$(cat '\(root.path)/state')" = live ] || { echo '{"error":{"kind":"finished"}}' >&2; exit 11; } ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let agent = ExternalAgent(id: "fake", name: "Fake", command: ["/bin/echo", "--session-id", "{bot_id}"],
                                  resumeCommand: ["/bin/echo", "--resume", "{bot_id}"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [agent])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        var bot = try dispatcher.createBot(name: "R", summary: nil, agentId: "fake", instructions: nil)
        bot.hasConversation = true
        try store.upsertBot(bot)
        let task = try store.writeInboxBundle(for: bot, prompt: "hi", context: ContextEnvelope())

        try await dispatcher.deliver(task: task, to: bot)
        let runs = logLines(log).filter { $0.hasPrefix("run ") }
        #expect(runs.count == 2)
        #expect(runs.last?.contains("--session-id") == true)
        #expect(logLines(log).contains { $0.hasPrefix("send ") })
    }

    @Test("终端仍在启动（输出未稳定）时投递会等待重试，而不是直接失败")
    func dispatchRetriesWhileStarting() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        try "2".write(to: root.appendingPathComponent("starting"), atomically: true, encoding: .utf8)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "C", agentId: "codex", workspacePath: root.path)

        try await runtime.dispatch(to: bot, message: "hi")
        #expect(logLines(log).filter { $0.contains("|send ") }.count == 3)
    }

    @Test("中文或超长名字的 Bot 也生成 herdr 合法的终端名（a-z 0-9 - _ .，≤32）")
    func herdrSafeSessionNames() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let names = ["新 Bot", "新 Bot 2", "数据分析助手", "🤖", "A very long bot name that exceeds herdr limits", "新 Bot"]
        var sessions: [String] = []
        for (index, name) in names.enumerated() {
            let bot = try dispatcher.createBot(name: index == names.count - 1 ? "新 Bot" : name, summary: nil, agentId: "codex", instructions: nil)
            sessions.append(bot.herdrSessionName)
        }
        let valid = try Regex("^[a-z0-9][a-z0-9._-]{0,31}$")
        for session in sessions {
            #expect(session.wholeMatch(of: valid) != nil, "\(session)")
        }
        #expect(sessions[0] == "bot-xin-bot")
        #expect(Set(sessions).count == sessions.count)
    }

    @Test("ask_user：问卷写入 AgentBot，用户在界面作答后返回给 Agent；用户忽略时告知 Agent")
    func askUserRoundTrip() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Writer", summary: nil, agentId: "codex", instructions: nil)
        let tools = BotCollaboration(dispatcher: dispatcher, caller: bot)
        let items = [
            BotQuestion.Item(question: "发到哪个频道？", header: "频道", options: [.init(label: "#release"), .init(label: "#general")], multiSelect: false),
            BotQuestion.Item(question: "要抄送谁？", header: nil, options: [.init(label: "PM"), .init(label: "QA")], multiSelect: true)
        ]

        async let reply = tools.askUser(items: items, pollInterval: .milliseconds(20), timeout: .seconds(5))
        var pending: BotQuestion?
        for _ in 0..<100 where pending == nil {
            try await Task.sleep(for: .milliseconds(20))
            pending = store.loadQuestions().first { $0.botId == bot.id }
        }
        let question = try #require(pending)
        #expect(question.items.count == 2)
        try store.answerQuestion(id: question.id, answers: [["#release"], ["PM", "QA"]])
        let text = try await reply
        #expect(text.contains("发到哪个频道？") && text.contains("#release"))
        #expect(text.contains("PM、QA"))
        #expect(store.loadQuestions().isEmpty)

        async let ignored = tools.askUser(items: [items[0]], pollInterval: .milliseconds(20), timeout: .seconds(5))
        var second: BotQuestion?
        for _ in 0..<100 where second == nil {
            try await Task.sleep(for: .milliseconds(20))
            second = store.loadQuestions().first
        }
        try store.removeQuestion(id: try #require(second).id)
        #expect(try await ignored.contains("用户没有回答"))
    }

    @Test("Bot 可以更新自己的名字、简介与头像（emoji 或图片，图片复制到 AgentBot 目录）")
    func updateOwnProfile() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Writer", summary: nil, agentId: "plain", instructions: nil)
        _ = try dispatcher.createBot(name: "Other", summary: nil, agentId: "plain", instructions: nil)
        let tools = BotCollaboration(dispatcher: dispatcher, caller: bot)

        _ = try tools.updateProfile(name: "文案", summary: "润色中文稿件", avatar: "✍️")
        var saved = try #require(store.loadBots().first { $0.id == bot.id })
        #expect(saved.name == "文案")
        #expect(saved.summary == "润色中文稿件")
        #expect(saved.avatar == "✍️")

        #expect(throws: BotCollaboration.Failure.self) { try tools.updateProfile(name: "Other", summary: nil, avatar: nil) }
        #expect(throws: BotCollaboration.Failure.self) { try tools.updateProfile(name: nil, summary: nil, avatar: "hello") }

        let image = root.appendingPathComponent("face.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: image)
        _ = try tools.updateProfile(name: nil, summary: nil, avatar: image.path)
        saved = try #require(store.loadBots().first { $0.id == bot.id })
        #expect(saved.avatar?.hasPrefix(store.avatarsDirURL.path) == true)
        #expect(FileManager.default.fileExists(atPath: saved.avatar ?? ""))
        #expect(saved.summary == "润色中文稿件")
    }
}
