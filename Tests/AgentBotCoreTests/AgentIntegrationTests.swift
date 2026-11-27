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
          get)
            if [ -f '\(started.path)' ]; then
              echo '{"name":"t","state":"live","status":{"state":"idle","app":"x"}}'
            else
              echo 'no such terminal' >&2; exit 1
            fi ;;
          send)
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
        let codexArgs = codex.launchCommand(for: bot, helpers: helpers)
        #expect(Array(codexArgs.prefix(4)) == ["/bin/codex", "--approve-for-me", "-c", "projects.\"/ws/a\".trust_level=\"trusted\""])
        // Codex 不读工作区 MCP 配置：agentbot 与 memory 通过 -c 传入，并带上 Bot 身份
        #expect(codexArgs.contains("mcp_servers.agentbot.command=\"\(helpers.mcpPath)\""))
        #expect(codexArgs.contains("mcp_servers.memory.args=[\"memory\"]"))
        #expect(codexArgs.contains("mcp_servers.agentbot.env={AGENTBOT_BOT_ID=\"b1\"}"))
        bot.hasConversation = true
        #expect(Array(codex.launchCommand(for: bot, helpers: helpers).prefix(3)) == ["/bin/codex", "resume", "--last"])

        let claude = ExternalAgent(id: "c", name: "C", command: ["/bin/claude", "--session-id", "{bot_id}"],
                                   resumeCommand: ["/bin/claude", "--resume", "{bot_id}"], integration: .claudeCode)
        #expect(claude.launchCommand(for: bot, helpers: helpers) == ["/bin/claude", "--resume", "b1"])
        bot.hasConversation = false
        #expect(claude.launchCommand(for: bot, helpers: helpers) == ["/bin/claude", "--session-id", "b1"])

        // 覆盖配置目录：通过 Agent 自己的环境变量传入
        var custom = claude
        custom.configDir = "/cfg/claude"
        #expect(custom.launchCommand(for: bot, helpers: helpers) == ["/usr/bin/env", "CLAUDE_CONFIG_DIR=/cfg/claude", "/bin/claude", "--session-id", "b1"])

        let agy = ExternalAgent(id: "agy", name: "agy", command: ["/bin/agy", "--mode", "auto"], integration: .agy)
        let args = agy.launchCommand(for: bot, helpers: helpers)
        #expect(args[args.count - 2] == "--settings")
        #expect(args.last == #"{"trustedWorkspaces":["/ws/a"]}"#)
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

    @Test("Claude Code 接入：工作区 .mcp.json、启用项目 MCP、在配置目录的 .claude.json 中信任工作目录")
    func claudeInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "C", agentId: "c", workspacePath: ws.path)
        var agent = ExternalAgent.claudeCode
        agent.configDir = root.appendingPathComponent("claude-cfg").path
        // 已有的用户配置不能丢
        try FileManager.default.createDirectory(atPath: agent.configDir!, withIntermediateDirectories: true)
        try Data(#"{"theme":"dark","projects":{"/other":{"x":1}}}"#.utf8).write(to: URL(fileURLWithPath: agent.configDir!).appendingPathComponent(".claude.json"))

        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".mcp.json"))) as? [String: Any]
        let servers = mcp?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["agentbot"]?["command"] as? String == helpers.mcpPath)
        #expect((servers?["memory"]?["env"] as? [String: String])?["AGENTBOT_BOT_ID"] == bot.id)
        let local = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".claude/settings.local.json"))) as? [String: Any]
        #expect(local?["enableAllProjectMcpServers"] as? Bool == true)

        let state = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: agent.configDir!).appendingPathComponent(".claude.json"))) as? [String: Any]
        let projects = state?["projects"] as? [String: [String: Any]]
        #expect(projects?[ws.path]?["hasTrustDialogAccepted"] as? Bool == true)
        #expect(projects?["/other"] != nil)
        #expect(state?["theme"] as? String == "dark")
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent("CLAUDE.md").path))
    }

    @Test("agy 接入：在配置目录安装全局插件，身份不写死（由工作目录识别）")
    func agyInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ExternalAgent.agy
        agent.configDir = root.appendingPathComponent("gemini").path
        let bot = Bot(name: "G", agentId: "agy", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let plugin = root.appendingPathComponent("gemini/config/plugins/agentbot")
        #expect(FileManager.default.fileExists(atPath: plugin.appendingPathComponent("plugin.json").path))
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("mcp_config.json"))) as? [String: Any]
        let servers = config?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["agentbot"]?["args"] as? [String] == ["serve"])
        #expect(servers?["agentbot"]?["env"] == nil)
    }

    @Test("指令块：只有 lead 带管理说明，并写明 memory namespace")
    func instructionsBlock() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let plain = ExternalAgent(id: "p", name: "P", command: ["true"], integration: .generic)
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
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .generic)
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

    @Test("Bot 可以更新自己的名字、简介与头像（emoji 或图片，图片复制到 AgentBot 目录）")
    func updateOwnProfile() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .generic)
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
