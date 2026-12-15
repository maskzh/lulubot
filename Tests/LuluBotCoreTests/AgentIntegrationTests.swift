import Foundation
import Testing
@testable import LuluBotCore

@Suite("外部 Agent、herdr 运行时与 Bot 协作")
struct AgentIntegrationTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-agent-tests-\(UUID().uuidString)", isDirectory: true)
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
            elif [ -f '\(started.path)' ] && [ -f '\(dir.path)/working' ]; then
              echo '{"name":"t","state":"live","status":{"state":"working","app":"x"}}'
            elif [ -f '\(started.path)' ] && [ -s '\(dir.path)/build' ]; then
              echo "{\\"name\\":\\"t\\",\\"state\\":\\"live\\",\\"labels\\":{\\"lulubot_build\\":\\"$(cat '\(dir.path)/build')\\"},\\"status\\":{\\"state\\":\\"idle\\",\\"app\\":\\"x\\"}}"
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
            fi
            # 与真实 herdr 一致：返回消息送进去时的 turn（由 turn 文件模拟），并记录最近一次投递供 read 回显
            if [ "$2" != "--force" ]; then printf '%s\\n' "$3" > '\(dir.path)/last_sent'; fi
            # 模拟 herdr send 回执里的发送时刻状态（有 send-status 文件时带上，如 working / idle）
            status=''
            if [ -f '\(dir.path)/send-status' ]; then status=',"status":"'$(cat '\(dir.path)/send-status')'"'; fi
            printf '{"sent":true,"turn":%s%s}\\n' "$(cat '\(dir.path)/turn' 2>/dev/null || echo 0)" "$status" ;;
          read)
            cat '\(dir.path)/last_sent' 2>/dev/null || true ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)
        return (hc, log)
    }

    private func logLines(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private let helpers = LuluBotHelpers(mcpPath: "/Apps/LuluBot.app/Contents/MacOS/lulubot-mcp", memoryPath: "/Apps/ai-memory")

    // MARK: - 启动命令

    @Test("启动命令：首次与恢复模板、{bot_id} 替换、按接入方式追加信任参数")
    func launchCommands() {
        var bot = Bot(id: "b1", name: "A", agentId: "codex", workspacePath: "/ws/a")
        let codex = ExternalAgent(id: "codex", name: "Codex", command: ["/bin/codex", "--approve-for-me"],
                                  resumeCommand: ["/bin/codex", "resume", "--last"], integration: .codex)
        let codexArgs = codex.launchCommand(for: bot, helpers: helpers)
        // 配置目录等 Agent 自身环境交给用户 shell，不再干预；Bot 终端前没人值守：git 不弹凭据输入、不打开编辑器
        // 并带上会话键（终端名），钩子据此记下 Agent 自己的会话 id
        let nonInteractive = ["GIT_TERMINAL_PROMPT=0", "GIT_EDITOR=true", "LULUBOT_SESSION_KEY=\(bot.herdrSessionName)"]
        #expect(Array(codexArgs.prefix(8)) == ["/usr/bin/env"] + nonInteractive + ["/bin/codex", "--approve-for-me", "-c", "projects.\"/ws/a\".trust_level=\"trusted\""])
        // Codex 不读工作区 MCP 配置：lulubot（含记忆工具）通过 -c 传入，并带上 Bot 身份；不再单独注入 memory
        #expect(codexArgs.contains("mcp_servers.lulubot.command=\"\(helpers.mcpPath)\""))
        #expect(!codexArgs.contains { $0.hasPrefix("mcp_servers.memory.") })
        #expect(codexArgs.contains("mcp_servers.lulubot.env={LULUBOT_BOT_ID=\"b1\"}"))
        #expect(codexArgs.contains("mcp_servers.lulubot.tool_timeout_sec=1800"))
        bot.hasConversation = true
        #expect(Array(codex.launchCommand(for: bot, helpers: helpers).prefix(7)) == ["/usr/bin/env"] + nonInteractive + ["/bin/codex", "resume", "--last"])

        let claude = ExternalAgent(id: "c", name: "C", command: ["/bin/claude", "--session-id", "{bot_id}"],
                                   resumeCommand: ["/bin/claude", "--resume", "{bot_id}"], integration: .claudeCode)
        // LuluBot 自己的 MCP 工具预先放行，reply 不会停在确认弹窗
        // 交互提问统一走 render：禁用自带提问与计划审批工具，并放宽 MCP 调用超时
        let claudeAllow = ["--allowedTools", "mcp__lulubot", "--disallowedTools", "AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]
        let claudeTimeout = nonInteractive + ["MCP_TOOL_TIMEOUT=1800000"]
        #expect(claude.launchCommand(for: bot, helpers: helpers) == ["/usr/bin/env"] + claudeTimeout + ["/bin/claude", "--resume", "b1"] + claudeAllow)
        bot.hasConversation = false
        #expect(claude.launchCommand(for: bot, helpers: helpers) == ["/usr/bin/env"] + claudeTimeout + ["/bin/claude", "--session-id", "b1"] + claudeAllow)

        let agy = ExternalAgent(id: "agy", name: "agy", command: ["/bin/agy", "--mode", "auto"], integration: .agy)
        let args = agy.launchCommand(for: bot, helpers: helpers)
        #expect(Array(args.prefix(5)) == ["/usr/bin/env"] + nonInteractive + ["/bin/agy"])
        #expect(args[args.count - 2] == "--settings")
        #expect(args.last == #"{"permissions":{"allow":["mcp(lulubot_lulubot/*)"]},"trustedWorkspaces":["/ws/a"]}"#)

        // Pi：按 {bot_id} 建立或恢复会话（启动与恢复同一条命令）；--approve 只对本次信任工作目录（加载 .pi 下的 MCP 与扩展），
        // 并强制上报 OSC 7501 状态
        let pi = ExternalAgent.pi
        let piArgs = ["/usr/bin/env"] + nonInteractive + ["PI_PROGRAM_STATUS=1", "pi", "--session-id", "b1", "--approve"]
        #expect(pi.launchCommand(for: bot, helpers: helpers) == piArgs)
        bot.hasConversation = true
        #expect(pi.launchCommand(for: bot, helpers: helpers, conversationId: "other") == piArgs)
        // 编码子 Agent：不绑定 Bot 会话，只信任目标目录
        #expect(pi.subagentLaunchCommand(cwd: "/repo") == ["pi", "--approve"])
    }

    @Test("Pi 接入：MCP 写在工作区 .pi/mcp.json（鹿鹿的工具直接暴露、放宽超时，保留用户的服务），过程钩子走工作区扩展")
    func piInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let mcpURL = ws.appendingPathComponent(".pi/mcp.json")
        try FileManager.default.createDirectory(at: mcpURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"mcpServers":{"mine":{"command":"x"}}}"#.write(to: mcpURL, atomically: true, encoding: .utf8)
        let bot = Bot(name: "P", agentId: "pi", workspacePath: ws.path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .pi, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: mcpURL)) as? [String: Any]
        let servers = config?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["mine"]?["command"] as? String == "x")
        #expect(servers?["lulubot"]?["args"] as? [String] == ["mcp", "serve"])
        #expect((servers?["lulubot"]?["env"] as? [String: String])?["LULUBOT_BOT_ID"] == bot.id)
        #expect(servers?["lulubot"]?["exposure"] as? String == "direct")
        #expect(servers?["lulubot"]?["timeout"] as? Int == 1800)
        #expect(servers?["memory"] == nil)

        let ext = try String(contentsOf: ws.appendingPathComponent(".pi/extensions/lulubot-progress.ts"), encoding: .utf8)
        #expect(ext.contains(ws.appendingPathComponent(".lulubot/progress-hook.sh").path))
        #expect(ext.contains("SessionStart") && ext.contains("ModelSelect") && ext.contains("PreToolUse") && ext.contains("PostToolUse") && ext.contains("Stop"))
        #expect(ext.contains("session_start") && ext.contains("model_select") && ext.contains("ctx?.model"))
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent(".lulubot/progress-hook.sh").path))
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent("AGENTS.md").path))
    }

    @Test("新版 server 带来不认识的接入方式时照样解码（旧客户端不能因此整个快照解码失败、反复断连）")
    func decodesUnknownIntegration() throws {
        let json = #"{"id":"x","name":"X","command":["x"],"integration":"future-agent","isBuiltin":true}"#
        let agent = try JSONDecoder().decode(ExternalAgent.self, from: Data(json.utf8))
        #expect(agent.id == "x")
        #expect(try JSONDecoder().decode(AgentIntegration.self, from: Data(#""pi""#.utf8)) == .pi)
    }

    @Test("内置 Agent 默认使用 auto 权限模式，入口命令可被用户配置覆盖")
    func agentOverrides() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        #expect(store.loadAgents().map(\.id) == ["claude-code", "codex", "agy", "pi"])
        #expect(ExternalAgent.claudeCode.command.contains("auto"))
        // 自动批准交给用户自己的 codex 配置（如 alias），内置再加会与 alias 重复，codex 直接报错退出
        #expect(!ExternalAgent.codex.command.contains("--approve-for-me"))
        #expect(!(ExternalAgent.codex.resumeCommand ?? []).contains("--approve-for-me"))
        #expect(ExternalAgent.agy.command.contains("auto"))

        var codex = ExternalAgent.codex
        codex.command = ["/opt/codex-nightly", "--approve-for-me"]
        try store.saveAgents(store.loadAgents().map { $0.id == codex.id ? codex : $0 })
        let loaded = store.loadAgents()
        #expect(loaded.first { $0.id == "codex" } == codex)
        #expect(loaded.first { $0.id == "claude-code" } == .claudeCode)
        // 未改动的内置 Agent 不落盘
        let saved = try JSONDecoder().decode([ExternalAgent].self, from: Data(contentsOf: store.agentsFileURL))
        #expect(saved.map(\.id) == ["codex"])

        // 改过的内置 Agent 仍在原位置
        var claude = ExternalAgent.claudeCode
        claude.command = ["/opt/claude"]
        try store.saveAgents(store.loadAgents().map { $0.id == claude.id ? claude : $0 })
        #expect(store.loadAgents().map(\.id) == ["claude-code", "codex", "agy", "pi"])
    }

    // MARK: - MCP 与信任注入

    @Test("Claude Code 接入：MCP 与启用设置都写在 Bot 工作区，不改动 Agent 自己的配置")
    func claudeInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "C", agentId: "c", workspacePath: ws.path)
        let agent = ExternalAgent.claudeCode

        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".mcp.json"))) as? [String: Any]
        let servers = mcp?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["lulubot"]?["command"] as? String == helpers.mcpPath)
        #expect(servers?["memory"] == nil)
        let local = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(".claude/settings.local.json"))) as? [String: Any]
        #expect(local?["enableAllProjectMcpServers"] as? Bool == true)
        // 指令统一写 AGENTS.md，并显式让 Claude Code 在没有 CLAUDE.md 时读取它（不依赖用户全局设置）
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent("AGENTS.md").path))
        #expect(!FileManager.default.fileExists(atPath: ws.appendingPathComponent("CLAUDE.md").path))
        #expect(local?["instructionFiles"] as? String == "claude-md-or-agents-md")

        // 临时目录位于 /var → /private/var 符号链接下，Agent 按真实路径判断信任
        let realPath = "/private" + ws.path
        #expect(ws.path.hasPrefix("/var/"))
        #expect(ExternalAgent.codex.trustArguments(workspace: ws.path).contains("projects.\"\(realPath)\".trust_level=\"trusted\""))
    }

    @Test("运行约定模板：变量替换、Lead 条件段落、本机覆盖模板优先，关键约定都在默认模板里")
    func botInstructionsTemplate() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let template = "名字 {{bot_name}}，记忆 {{memory_namespace}}，未知 [{{nope}}]\n{{#lead}}\n只有 lead\n{{/lead}}\n结尾"
        let lead = Bot(name: "鹿鹿", agentId: "p", workspacePath: "/tmp/l", isLead: true)
        let worker = Bot(name: "助手", agentId: "p", workspacePath: "/tmp/w")
        #expect(BotInstructions.render(template, for: lead) == "名字 鹿鹿，记忆 bot-lulu，未知 []\n只有 lead\n结尾")
        #expect(BotInstructions.render(template, for: worker) == "名字 助手，记忆 bot-zhushou，未知 []\n结尾")

        // 默认模板包含关键约定；Lead 段落只给 Lead
        let leadText = BotInstructions.render(BotInstructions.defaultTemplate, for: lead)
        for key in ["reply", "post", "render", "task_id", "bot_memory_*", "bot-lulu", "拿不准时写记忆", "bot_create"] {
            #expect(leadText.contains(key), "默认模板缺少 \(key)")
        }
        // 不再抑制过程说明：开工先 post 告知计划，收到补充先 post 确认；旧工具名 progress 不再出现
        #expect(!leadText.contains("不含过程日志"))
        #expect(!leadText.contains("progress"))
        #expect(leadText.contains("先调一次 `post`（传入 `task_id`）告知准备做什么"))
        #expect(leadText.contains("先 `post` 确认"))
        // 其他 Bot 发来的请求不要调用 post
        #expect(leadText.contains("其他 Bot 发来的请求。不要调用 `post`"))
        // 卡片表格收敛：纯表格直接用 Markdown 写在 reply 中，Table 仅在搭配图表/表单等富卡片内容时结合使用
        #expect(leadText.contains("不要单独调用 `render` 渲染纯表格卡片"))
        #expect(leadText.contains("`Table` 仅在搭配 `Chart`"))
        #expect(!leadText.contains("也可以用 interactive 卡片配表格或图表展示"))
        // 定时任务：优先使用原生 schedule_* 工具，触发消息格式清晰，结果用不带 task_id 的 post 汇报
        #expect(leadText.contains("schedule_create"))
        #expect(leadText.contains("<lulubot schedule=\"<id>\" name=\"<名字>\">"))
        #expect(leadText.contains("不带 `task_id` 的 `post`"))
        #expect(!BotInstructions.render(BotInstructions.defaultTemplate, for: worker).contains("bot_create"))
        #expect(!leadText.contains("{{"))

        // 本机覆盖模板：存在且非空时优先，写进 Bot 的 AGENTS.md 托管块
        let shared = root.appendingPathComponent("shared")
        #expect(BotInstructions.template(sharedDir: shared) == BotInstructions.defaultTemplate)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        try "# 自定义约定\n- 我是 {{bot_name}}".write(to: shared.appendingPathComponent(BotInstructions.overrideFileName), atomically: true, encoding: .utf8)
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "X", agentId: "codex", workspacePath: ws.path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot, agent: .codex, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root,
            instructionsTemplate: BotInstructions.template(sharedDir: shared)
        )
        let text = try String(contentsOf: ws.appendingPathComponent("AGENTS.md"), encoding: .utf8)
        #expect(text.contains("- 我是 X"))
        #expect(!text.contains("LuluBot 运行约定"))
    }

    @Test("用户自己在 Bot 目录加的 MCP 与技能（含软链）在重新准备工作区后保留；鹿鹿只管理自己写入的部分")
    func userAddedCapabilitiesPreserved() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let shared = root.appendingPathComponent("shared-skills")
        try FileManager.default.createDirectory(at: shared.appendingPathComponent("team-skill"), withIntermediateDirectories: true)
        var bot = Bot(name: "C", agentId: "claude-code", workspacePath: ws.path, enabledSkills: ["team-skill"])
        let sharedMCP = SharedMCPServer(name: "team-mcp", command: "team", args: [], env: [:])
        bot.enabledMCPs = ["team-mcp"]
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .claudeCode, helpers: helpers, sharedMCPs: [sharedMCP], sharedSkillsDir: shared)

        // 用户自己加 MCP、普通技能目录与软链技能
        let mcpURL = ws.appendingPathComponent(".mcp.json")
        var mcp = try JSONSerialization.jsonObject(with: Data(contentsOf: mcpURL)) as? [String: Any] ?? [:]
        var servers = mcp["mcpServers"] as? [String: Any] ?? [:]
        servers["my-mcp"] = ["command": "my-mcp-server", "args": []]
        mcp["mcpServers"] = servers
        try JSONSerialization.data(withJSONObject: mcp).write(to: mcpURL)
        let skills = ws.appendingPathComponent(".claude/skills")
        try FileManager.default.createDirectory(at: skills.appendingPathComponent("my-skill"), withIntermediateDirectories: true)
        let external = root.appendingPathComponent("elsewhere/linked-skill")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: skills.appendingPathComponent("linked-skill"), withDestinationURL: external)

        // 取消勾选共享技能与共享 MCP 后重新准备
        bot.enabledSkills = []
        bot.enabledMCPs = []
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .claudeCode, helpers: helpers, sharedMCPs: [sharedMCP], sharedSkillsDir: shared)

        let after = (try JSONSerialization.jsonObject(with: Data(contentsOf: mcpURL)) as? [String: Any])?["mcpServers"] as? [String: Any] ?? [:]
        #expect(after["my-mcp"] != nil, "用户自己加的 MCP 保留")
        #expect(after["lulubot"] != nil)
        #expect(after["memory"] == nil, "已并入 lulubot 的旧 memory 服务清掉")
        #expect(after["team-mcp"] == nil, "取消勾选的共享 MCP 移除")
        let fm = FileManager.default
        #expect(fm.fileExists(atPath: skills.appendingPathComponent("my-skill").path))
        #expect((try? fm.destinationOfSymbolicLink(atPath: skills.appendingPathComponent("linked-skill").path)) != nil, "用户的软链技能保留")
        #expect((try? fm.destinationOfSymbolicLink(atPath: skills.appendingPathComponent("team-skill").path)) == nil, "取消勾选的共享技能软链移除")
    }

    @Test("agy 接入：插件安装在 Bot 工作区（.agents/plugins），带上 Bot 身份与过程钩子，不改动 agy 配置目录")
    func agyInjection() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let agent = ExternalAgent.agy
        let bot = Bot(name: "G", agentId: "agy", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let plugin = root.appendingPathComponent("ws/.agents/plugins/lulubot")
        #expect(FileManager.default.fileExists(atPath: plugin.appendingPathComponent("plugin.json").path))
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("mcp_config.json"))) as? [String: Any]
        let servers = config?["mcpServers"] as? [String: [String: Any]]
        #expect(servers?["lulubot"]?["args"] as? [String] == ["mcp", "serve"])
        #expect((servers?["lulubot"]?["env"] as? [String: String])?["LULUBOT_BOT_ID"] == bot.id)

        let hooks = try JSONSerialization.jsonObject(with: Data(contentsOf: plugin.appendingPathComponent("hooks.json"))) as? [String: Any]
        let progressHook = hooks?["lulubot-progress"] as? [String: Any]
        #expect(progressHook?["enabled"] as? Bool == true)
        let preTool = progressHook?["PreToolUse"] as? [[String: Any]]
        #expect(preTool?.first?["matcher"] as? String == "*")
        let cmd = ((preTool?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String) ?? ""
        #expect(cmd.hasSuffix(".lulubot/progress-hook.sh' allow"))
        let postCmd = (((progressHook?["PostToolUse"] as? [[String: Any]])?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String) ?? ""
        #expect(postCmd.hasSuffix(" empty"))
        let script = try String(contentsOf: root.appendingPathComponent("ws/.lulubot/progress-hook.sh"), encoding: .utf8)
        #expect(script.contains("hook --bot-id '\(bot.id)'"))
        #expect((progressHook?["PostToolUse"] as? [[String: Any]])?.first?["matcher"] as? String == "*")
        #expect((progressHook?["SessionStart"] as? [[String: Any]])?.count == 1)
        #expect(((progressHook?["SessionStart"] as? [[String: Any]])?.first?["command"] as? String)?.hasSuffix(".lulubot/progress-hook.sh' empty") == true)
        #expect((progressHook?["PreInvocation"] as? [[String: Any]])?.count == 1)
        #expect((progressHook?["Stop"] as? [[String: Any]])?.count == 1)
    }

    @Test("Codex 过程钩子：会话内打开 codex_hooks，钩子写在 Bot 工作区 .codex/hooks.json（保留用户钩子）；apply_patch 归一为文件编辑")
    func codexProgressHooks() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "X", agentId: "codex", workspacePath: ws.path)
        let agent = ExternalAgent.codex
        let hooksURL = ws.appendingPathComponent(".codex/hooks.json")
        try FileManager.default.createDirectory(at: hooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"my-guard.sh"}]}]}}"#.utf8).write(to: hooksURL)

        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        let hooks = (try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any])?["hooks"] as? [String: Any]
        #expect((hooks?["PreToolUse"] as? [[String: Any]])?.count == 2)
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"] {
            let ours = (hooks?[event] as? [[String: Any]] ?? []).filter {
                (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("progress-hook.sh") == true
            }
            #expect(ours.count == 1, "\(event) 应恰好一条鹿鹿钩子")
        }
        #expect(FileManager.default.fileExists(atPath: ws.appendingPathComponent(".lulubot/progress-hook.sh").path))
        // 开关只对本次会话生效，不改 Codex 自己的配置
        #expect(agent.launchCommand(for: bot, helpers: helpers).joined(separator: " ").contains("-c features.codex_hooks=true"))

        // 钩子配置文件被改坏（非法 JSON）：不覆盖、不阻塞投递，只是跳过钩子
        try Data("{ broken".utf8).write(to: hooksURL)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        #expect(try String(contentsOf: hooksURL, encoding: .utf8) == "{ broken")

        // Codex 的载荷与 Claude 同构；apply_patch 归一为文件编辑并取出文件名；shell 类工具归一为运行命令并保留完整命令
        let patch = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Update File: Sources/App.swift\n@@\n-a\n+b\n*** End Patch\n"}}"#.utf8),
            botId: bot.id
        )
        #expect(patch.activity?.kind == .editingFile && patch.activity?.detail == "App.swift")
        let added = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"apply_patch","tool_input":{"command":"*** Begin Patch\n*** Add File: notes.md\n+hi\n*** End Patch\n"}}"#.utf8),
            botId: bot.id
        )
        #expect(added.activity?.kind == .writingFile && added.activity?.detail == "notes.md")
        let codexExec = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"exec_command","tool_input":{"cmd":"cd /Users/demo/project && swift test --filter LuluBotCoreTests | tail -n 20"}}"#.utf8),
            botId: bot.id
        )
        #expect(codexExec.activity?.kind == .runningCommand)
        #expect(codexExec.activity?.detail == "cd /Users/demo/project && swift test --filter LuluBotCoreTests | tail -n 20")
        let codexShellCmd = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"shell_command","tool_input":{"command":"git log --oneline -n 10 -- Sources/LuluBotCore/Services/BotActivityBridge.swift"}}"#.utf8),
            botId: bot.id
        )
        #expect(codexShellCmd.activity?.kind == .runningCommand)
        #expect(codexShellCmd.activity?.detail == "git log --oneline -n 10 -- Sources/LuluBotCore/Services/BotActivityBridge.swift")
        let codexShellArgv = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"shell","tool_input":{"command":["/usr/bin/env","swift","test","--parallel","--filter","LuluBotCoreTests"]}}"#.utf8),
            botId: bot.id
        )
        #expect(codexShellArgv.activity?.kind == .runningCommand)
        #expect(codexShellArgv.activity?.detail == "/usr/bin/env swift test --parallel --filter LuluBotCoreTests")
    }

    @Test("记忆召回：Claude Code / Codex / agy 会话开始时用 ai-memory boot 召回本 Bot 记忆；指令文件说明用 bot_memory_* 管理记忆")
    func memoryBootHook() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let memory = MemoryBootHook.Location(database: root.appendingPathComponent("memory.db"), home: root.appendingPathComponent("memory-home"))
        // 假的 ai-memory：打印收到的参数与 HOME，便于检查脚本调用方式
        let fake = root.appendingPathComponent("fake-memory")
        try "#!/bin/sh\necho \"HOME=$HOME $*\"\n".write(to: fake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let fakeHelpers = LuluBotHelpers(mcpPath: helpers.mcpPath, memoryPath: fake.path)
        try Data().write(to: memory.database)

        for (agent, settingsPath, instructions) in [
            (ExternalAgent.claudeCode, ".claude/settings.local.json", "AGENTS.md"),
            (ExternalAgent.codex, ".codex/hooks.json", "AGENTS.md")
        ] {
            let ws = root.appendingPathComponent("ws-\(agent.id)")
            let bot = Bot(name: "鹿鹿", agentId: agent.id, workspacePath: ws.path)
            try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: fakeHelpers, sharedMCPs: [], sharedSkillsDir: root, memory: memory)
            try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: fakeHelpers, sharedMCPs: [], sharedSkillsDir: root, memory: memory)

            let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(settingsPath))) as? [String: Any]
            let groups = (settings?["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]] ?? []
            #expect(groups.count == 2, "\(agent.id) SessionStart 应同时包含过程钩子与记忆召回钩子，且重复准备不叠加")
            let commands = groups.compactMap { (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String) }
            #expect(commands.filter { $0.contains(ProgressHookInstaller.scriptRelativePath) }.count == 1)
            #expect(commands.filter { $0.contains(MemoryBootHook.scriptRelativePath) }.count == 1)

            let output = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: ws).path, arguments: [], timeout: 5)
            #expect(output.contains("HOME=\(memory.home.path)"))
            #expect(output.contains("boot --quiet"))
            #expect(output.contains("--namespace \(bot.memoryNamespace)"))
            #expect(output.contains("--db \(memory.database.path)"))
            // 再召回所有 Bot 共享的记忆
            #expect(output.contains("--namespace \(MemoryBootHook.sharedNamespace) --limit \(MemoryBootHook.recallLimit)"))

            let text = try String(contentsOf: ws.appendingPathComponent(instructions), encoding: .utf8)
            #expect(text.contains("bot_memory_*"))
            // 角色设定与记忆的界限
            #expect(text.contains("角色设定"))
            #expect(text.contains("拿不准时写记忆"))
            #expect(text.contains("`\(MemoryBootHook.sharedNamespace)`"))

            // 关闭记忆能力后重新准备：移除召回钩子，指令文件不再提记忆工具
            let disabled = bot.togglingToolGroup(.memory, enabled: false)
            try WorkspaceProvisioner.prepareWorkspace(for: disabled, agent: agent, helpers: fakeHelpers, sharedMCPs: [], sharedSkillsDir: root, memory: memory)
            let reSettings = try JSONSerialization.jsonObject(with: Data(contentsOf: ws.appendingPathComponent(settingsPath))) as? [String: Any]
            let reGroups = (reSettings?["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]] ?? []
            let reCommands = reGroups.compactMap { (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String) }
            #expect(!reCommands.contains { $0.contains(MemoryBootHook.scriptRelativePath) }, "\(agent.id) 关闭记忆后不应保留召回钩子")
            let reText = try String(contentsOf: ws.appendingPathComponent(instructions), encoding: .utf8)
            #expect(!reText.contains("bot_memory_"))
        }

        // agy：SessionStart 写在工作区插件 hooks.json，输出 JSON（injectSteps 系统消息）；任何情况都输出合法 JSON
        let agyWs = root.appendingPathComponent("ws-agy")
        let agyBot = Bot(name: "G", agentId: "agy", workspacePath: agyWs.path)
        try WorkspaceProvisioner.prepareWorkspace(for: agyBot, agent: .agy, helpers: fakeHelpers, sharedMCPs: [], sharedSkillsDir: root, memory: memory)
        let agyHooks = try JSONSerialization.jsonObject(with: Data(contentsOf: agyWs.appendingPathComponent(".agents/plugins/lulubot/hooks.json"))) as? [String: Any]
        let agyStart = (agyHooks?["lulubot-progress"] as? [String: Any])?["SessionStart"] as? [[String: Any]] ?? []
        let agyCommands = agyStart.compactMap { $0["command"] as? String }
        #expect(agyStart.count == 2)
        #expect(agyCommands.contains { $0.contains(ProgressHookInstaller.scriptRelativePath) && $0.hasSuffix(" empty") })
        #expect(agyCommands.contains { $0.contains(MemoryBootHook.scriptRelativePath) && $0.hasSuffix(" agy") })
        let agyOutput = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: agyWs).path, arguments: ["agy"], timeout: 5)
        let injected = try JSONSerialization.jsonObject(with: Data(agyOutput.utf8)) as? [String: Any]
        let message = (((injected?["injectSteps"] as? [[String: Any]])?.first?["systemMessage"] as? [String: Any])?["systemMessage"] as? String) ?? ""
        #expect(message.contains("--namespace \(agyBot.memoryNamespace)"))
        #expect(message.contains("--namespace \(MemoryBootHook.sharedNamespace)"))
        let agyEmpty = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: agyWs).path, arguments: ["agy"], timeout: 5)
        #expect(!agyEmpty.isEmpty)
        try WorkspaceProvisioner.prepareWorkspace(
            for: agyBot, agent: .agy, helpers: LuluBotHelpers(mcpPath: helpers.mcpPath, memoryPath: root.appendingPathComponent("missing/ai-memory").path),
            sharedMCPs: [], sharedSkillsDir: root, memory: memory
        )
        let agyMissing = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: agyWs).path, arguments: ["agy"], timeout: 5)
        #expect(agyMissing.trimmingCharacters(in: .whitespacesAndNewlines) == "{}")

        // 本 Bot 没有记忆时 boot 会回退加载全局记忆（其他 Bot 的），必须丢弃，避免串记忆
        let fallbackFake = root.appendingPathComponent("fallback-memory")
        try "#!/bin/sh\necho '#   namespace:  global (fallback: loaded 1 memory from global Long tier)'\necho '- other bot memory'\n".write(to: fallbackFake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fallbackFake.path)
        let fallbackWs = root.appendingPathComponent("ws-fallback")
        let fallbackBot = Bot(name: "F", agentId: "claude-code", workspacePath: fallbackWs.path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: fallbackBot, agent: .claudeCode, helpers: LuluBotHelpers(mcpPath: helpers.mcpPath, memoryPath: fallbackFake.path),
            sharedMCPs: [], sharedSkillsDir: root, memory: memory
        )
        #expect(try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: fallbackWs).path, arguments: [], timeout: 5).isEmpty)

        // 本 Bot 无记忆（回退被丢弃）但共享记忆有内容：只输出共享记忆
        let sharedFake = root.appendingPathComponent("shared-memory")
        try """
        #!/bin/sh
        case "$*" in
          *"--namespace \(MemoryBootHook.sharedNamespace) "*) echo '- shared memory' ;;
          *) echo '#   namespace:  global (fallback: loaded 1 memory from global Long tier)'; echo '- other bot memory' ;;
        esac

        """.write(to: sharedFake, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sharedFake.path)
        try WorkspaceProvisioner.prepareWorkspace(
            for: fallbackBot, agent: .claudeCode, helpers: LuluBotHelpers(mcpPath: helpers.mcpPath, memoryPath: sharedFake.path),
            sharedMCPs: [], sharedSkillsDir: root, memory: memory
        )
        let sharedOnly = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: fallbackWs).path, arguments: [], timeout: 5)
        #expect(sharedOnly.trimmingCharacters(in: .whitespacesAndNewlines) == "- shared memory")

        // 记忆库还不存在（从未写过记忆）：不调用 boot（它会输出一段警告头）
        let noDbWs = root.appendingPathComponent("ws-nodb")
        let noDbBot = Bot(name: "N", agentId: "claude-code", workspacePath: noDbWs.path)
        let noDb = MemoryBootHook.Location(database: root.appendingPathComponent("none.db"), home: memory.home)
        try WorkspaceProvisioner.prepareWorkspace(for: noDbBot, agent: .claudeCode, helpers: fakeHelpers, sharedMCPs: [], sharedSkillsDir: root, memory: noDb)
        #expect(try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: noDbWs).path, arguments: [], timeout: 5).isEmpty)

        // ai-memory 不存在（鹿鹿被移动 / 卸载）：脚本静默 0 退出，不影响会话启动
        let ws = root.appendingPathComponent("ws-missing")
        let bot = Bot(name: "M", agentId: "claude-code", workspacePath: ws.path)
        let missing = LuluBotHelpers(mcpPath: helpers.mcpPath, memoryPath: root.appendingPathComponent("missing/ai-memory").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .claudeCode, helpers: missing, sharedMCPs: [], sharedSkillsDir: root, memory: memory)
        let output = try ProcessRunner.run(executable: MemoryBootHook.scriptURL(workspace: ws).path, arguments: [], timeout: 5)
        #expect(output.isEmpty)
    }

    @Test("统一过程钩子：Claude Code 写入工作区 settings 且保留用户钩子；载荷归一；入口脚本在鹿鹿缺失时仍立即放行")
    func unifiedProgressHooks() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let ws = root.appendingPathComponent("ws")
        let bot = Bot(name: "C", agentId: "claude-code", workspacePath: ws.path)
        let agent = ExternalAgent.claudeCode
        // 用户自己已有的钩子必须保留
        let settingsURL = ws.appendingPathComponent(".claude/settings.local.json")
        try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"my-guard.sh"}]}]}}"#.utf8).write(to: settingsURL)

        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: agent, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        let hooks = settings?["hooks"] as? [String: Any]
        let pre = hooks?["PreToolUse"] as? [[String: Any]] ?? []
        #expect(pre.count == 2)
        #expect(pre.contains { (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String) == "my-guard.sh" })
        for event in ["SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop"] {
            let groups = hooks?[event] as? [[String: Any]] ?? []
            let ours = groups.filter { (($0["hooks"] as? [[String: Any]])?.first?["command"] as? String)?.contains("progress-hook.sh") == true }
            #expect(ours.count == 1, "\(event) 应恰好一条鹿鹿钩子（重复准备不叠加）")
        }
        #expect(settings?["enableAllProjectMcpServers"] as? Bool == true)

        // Claude 载荷归一为与 agy 相同的活动
        let botId = bot.id
        let readOut = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/App.swift"}}"#.utf8),
            botId: botId
        )
        #expect(readOut.activity?.kind == .readingFile && readOut.activity?.detail == "App.swift")
        let bashOut = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"cd /repo && swift test --parallel","description":"Run tests"}}"#.utf8),
            botId: botId
        )
        #expect(bashOut.activity?.kind == .runningCommand && bashOut.activity?.detail == "cd /repo && swift test --parallel")
        let mcpOut = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"mcp__lulubot__reply","tool_input":{}}"#.utf8),
            botId: botId
        )
        #expect(mcpOut.activity?.kind == .preparingReply)
        // post 调用归一为 detail「post」
        for payload in [
            #"{"hook_event_name":"PreToolUse","tool_name":"mcp__lulubot__post","tool_input":{}}"#,
            #"{"hookEventName":"PreToolUse","toolCall":{"name":"call_mcp_tool","args":{"ToolName":"post"}}}"#,
        ] {
            let out = AgentHookHandler.process(inputData: Data(payload.utf8), botId: botId)
            #expect(out.activity?.kind == .callingTool && out.activity?.detail == "post")
        }
        let promptOut = AgentHookHandler.process(inputData: Data(#"{"hook_event_name":"UserPromptSubmit","prompt":"hi"}"#.utf8), botId: botId, previous: bashOut.activity)
        #expect(promptOut.activity?.kind == .thinking)
        let todoOut = AgentHookHandler.process(inputData: Data(#"{"hook_event_name":"PreToolUse","tool_name":"TodoWrite","tool_input":{}}"#.utf8), botId: botId)
        #expect(todoOut.activity == nil)
        #expect(AgentHookHandler.process(inputData: Data(#"{"hook_event_name":"Stop"}"#.utf8), botId: botId).shouldClear)

        // 入口脚本：lulubot-mcp 不存在（鹿鹿被移动 / 卸载）时依然 0 退出并立即放行
        let missingHelpers = LuluBotHelpers(mcpPath: root.appendingPathComponent("missing/lulubot-mcp").path, memoryPath: nil)
        try ProgressHookInstaller.writeScript(botId: botId, helpers: missingHelpers, workspace: ws)
        let scriptPath = ProgressHookInstaller.scriptURL(workspace: ws).path
        for (reply, expected) in [("allow", #"{"decision":"allow"}"#), ("empty", "{}"), ("none", "")] {
            let start = Date()
            let output = try ProcessRunner.run(executable: scriptPath, arguments: [reply], timeout: 5)
            #expect(output.trimmingCharacters(in: .whitespacesAndNewlines) == expected)
            #expect(Date().timeIntervalSince(start) < 1)
        }

        // 入口脚本：上报进程很慢时也不阻塞（后台执行）
        let slow = root.appendingPathComponent("slow-mcp")
        try "#!/bin/sh\ncat > /dev/null\nsleep 3\n".write(to: slow, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: slow.path)
        try ProgressHookInstaller.writeScript(botId: botId, helpers: LuluBotHelpers(mcpPath: slow.path, memoryPath: nil), workspace: ws)
        let slowStart = Date()
        let slowOutput = try ProcessRunner.run(executable: scriptPath, arguments: ["allow"], timeout: 5)
        #expect(slowOutput.contains("allow"))
        #expect(Date().timeIntervalSince(slowStart) < 1.5)
    }

    @Test("Hook 模型名解析：兼容 model 字符串/对象与 modelName，忽略空值与非法载荷，SessionStart/ModelSelect 不干扰活动状态")
    func hookModelNameParsing() {
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"hook_event_name":"SessionStart","model":"claude-opus-4-6"}"#.utf8)) == "claude-opus-4-6")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":"  gpt-5.4 \n"}"#.utf8)) == "gpt-5.4")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":{"id":"claude-sonnet-4-5","name":"Sonnet 4.5"}}"#.utf8)) == "claude-sonnet-4-5")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":{"id":"  ","name":"o3-mini"}}"#.utf8)) == "o3-mini")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"hookEventName":"PreToolUse","modelName":"gemini-3-pro"}"#.utf8)) == "gemini-3-pro")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":"   ","modelName":"gemini-3-flash"}"#.utf8)) == "gemini-3-flash")
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":""}"#.utf8)) == nil)
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"model":"   "}"#.utf8)) == nil)
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"modelName":"  "}"#.utf8)) == nil)
        #expect(AgentHookHandler.modelName(inputData: Data(#"{"hook_event_name":"Stop"}"#.utf8)) == nil)
        #expect(AgentHookHandler.modelName(inputData: Data("not-json".utf8)) == nil)

        // SessionStart / ModelSelect 不触发活动状态或清除
        let sessionStartOutcome = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"SessionStart","model":"claude-opus-4-6"}"#.utf8),
            botId: "bot-1"
        )
        #expect(sessionStartOutcome == AgentHookHandler.Outcome())
        let modelSelectOutcome = AgentHookHandler.process(
            inputData: Data(#"{"hook_event_name":"ModelSelect","model":"gpt-5.4"}"#.utf8),
            botId: "bot-1"
        )
        #expect(modelSelectOutcome == AgentHookHandler.Outcome())
    }

    @Test("agy 生命周期钩子解析、双语过程文案与跨进程活动通道（fail-open）")
    func agyHookActivityBridgeAndLocalization() throws {
        let originalLang = L10n.preferredLanguage
        defer { L10n.preferredLanguage = originalLang }

        let botId = "bot-agy-123"
        let now = Date(timeIntervalSince1970: 1_795_920_000)

        let editInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"id":"t2","name":"edit_file","args":{"Path":"/repo/Sources/ChatTranscriptView.swift"}}}
        """#.utf8)
        let editOutcome = AgentHookHandler.process(inputData: editInput, botId: botId, now: now)
        #expect(editOutcome.activity?.kind == .editingFile)
        #expect(editOutcome.activity?.detail == "ChatTranscriptView.swift")
        L10n.preferredLanguage = .zhHans
        #expect(editOutcome.activity?.localizedMessage == "编辑 ChatTranscriptView.swift")

        let cmdInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"id":"t3","name":"run_command","args":{"CommandLine":"swift test","toolSummary":"Run swift test suite"}}}
        """#.utf8)
        let cmdOutcome = AgentHookHandler.process(inputData: cmdInput, botId: botId, now: now)
        #expect(cmdOutcome.activity?.kind == .runningCommand)
        #expect(cmdOutcome.activity?.detail == "swift test")
        let compoundInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"name":"run_command","args":{"CommandLine":"cd /repo && SDKROOT=/x swift build -c release","toolSummary":"Build app"}}}
        """#.utf8)
        #expect(AgentHookHandler.process(inputData: compoundInput, botId: botId, now: now).activity?.detail == "cd /repo && SDKROOT=/x swift build -c release")

        // 超长命令（>60 字符、>4 词、含管道、长路径、多行与多余空白）仅折叠为空格单行，不做截断
        let longMultilineInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"name":"run_command","args":{"CommandLine":"  /usr/local/bin/swift   test \\\n  --filter LuluBotCoreTests && /opt/homebrew/bin/rg -n \"BotActivityBridge\" Sources/LuluBotCore/Services/BotActivityBridge.swift | head -n 5  "}}}
        """#.utf8)
        let longOutcome = AgentHookHandler.process(inputData: longMultilineInput, botId: botId, now: now)
        #expect(longOutcome.activity?.kind == .runningCommand)
        #expect(longOutcome.activity?.detail == #"/usr/local/bin/swift test \ --filter LuluBotCoreTests && /opt/homebrew/bin/rg -n "BotActivityBridge" Sources/LuluBotCore/Services/BotActivityBridge.swift | head -n 5"#)

        // 极端长命令（如整段 heredoc）只保留兜底上限内的前缀，避免整段写入活动与事件
        let hugeCommand = "cat <<'EOF' > notes.md " + String(repeating: "x", count: AgentHookHandler.detailMaxLength * 2)
        let hugeInput = try JSONSerialization.data(withJSONObject: [
            "hookEventName": "PreToolUse",
            "toolCall": ["name": "run_command", "args": ["CommandLine": hugeCommand]]
        ])
        let hugeDetail = try #require(AgentHookHandler.process(inputData: hugeInput, botId: botId, now: now).activity?.detail)
        #expect(hugeDetail == String(hugeCommand.prefix(AgentHookHandler.detailMaxLength)) + "…")

        let mcpMemoryInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"id":"t4","name":"call_mcp_tool","args":{"ServerName":"lulubot_memory","ToolName":"memory_store"}}}
        """#.utf8)
        #expect(AgentHookHandler.process(inputData: mcpMemoryInput, botId: botId, now: now).activity?.kind == .accessingMemory)

        let mcpReplyInput = Data(#"""
        {"hookEventName":"PreToolUse","toolCall":{"id":"t5","name":"call_mcp_tool","args":{"ServerName":"lulubot_lulubot","ToolName":"reply"}}}
        """#.utf8)
        #expect(AgentHookHandler.process(inputData: mcpReplyInput, botId: botId, now: now).activity?.kind == .preparingReply)

        // 内部 checklist 工具不覆盖状态
        let stepsInput = Data(#"{"hookEventName":"PreToolUse","toolCall":{"name":"update_steps","args":{}}}"#.utf8)
        let stepsOutcome = AgentHookHandler.process(inputData: stepsInput, botId: botId, now: now)
        #expect(stepsOutcome.activity == nil && !stepsOutcome.shouldClear)

        // 回合状态机：新回合 → 思考中；工具 → 步骤 +1；工具结束 → 思考中并带上一步；回合中途 PreInvocation 不改动；Stop 清除
        let start = AgentHookHandler.process(inputData: Data(#"{"hookEventName":"PreInvocation","invocationNum":0}"#.utf8), botId: botId, previous: nil, now: now)
        #expect(start.activity?.kind == .thinking)
        #expect(start.activity?.localizedMessage == "思考中")
        let tool1 = AgentHookHandler.process(inputData: editInput, botId: botId, previous: start.activity, now: now)
        #expect(tool1.activity?.step == 1)
        let post1 = AgentHookHandler.process(
            inputData: Data(#"{"hookEventName":"PostToolUse","toolCall":{"name":"edit_file","args":{"Path":"/repo/A.swift"}}}"#.utf8),
            botId: botId, previous: tool1.activity, now: now
        )
        #expect(post1.activity?.kind == .thinking)
        #expect(post1.activity?.step == 1)
        #expect(post1.activity?.localizedMessage == "思考中")
        // 工具结束后的最短展示时长内仍显示刚完成的工具动作，之后回到「思考中」
        #expect(post1.activity?.displayed(at: now).localizedMessage == "编辑 A.swift")
        #expect(post1.activity?.displayed(at: now.addingTimeInterval(BotActivityBridge.minimumToolDisplaySeconds + 0.1)).localizedMessage == "思考中")
        L10n.preferredLanguage = .english
        #expect(post1.activity?.localizedMessage == "Thinking")
        L10n.preferredLanguage = .zhHans
        let midInvocation = AgentHookHandler.process(inputData: Data(#"{"hookEventName":"PreInvocation"}"#.utf8), botId: botId, previous: post1.activity, now: now)
        #expect(midInvocation.activity == nil && !midInvocation.shouldClear)
        let tool2 = AgentHookHandler.process(inputData: cmdInput, botId: botId, previous: post1.activity, now: now)
        #expect(tool2.activity?.step == 2)
        let postSteps = AgentHookHandler.process(inputData: Data(#"{"hookEventName":"PostToolUse","toolCall":{"name":"update_steps"}}"#.utf8), botId: botId, previous: tool2.activity, now: now)
        #expect(postSteps.activity == nil && !postSteps.shouldClear)
        let staleStart = AgentHookHandler.process(
            inputData: Data(#"{"hookEventName":"PreInvocation"}"#.utf8),
            botId: botId, previous: post1.activity, now: now.addingTimeInterval(BotActivityBridge.staleThresholdSeconds + 1)
        )
        #expect(staleStart.activity?.kind == .thinking)
        let stop = AgentHookHandler.process(inputData: Data(#"{"hookEventName":"Stop"}"#.utf8), botId: botId, previous: tool2.activity, now: now)
        #expect(stop.shouldClear && stop.activity == nil)

        // 异常输入 fail-open
        let invalid = AgentHookHandler.process(inputData: Data("not-json".utf8), botId: botId, now: now)
        #expect(invalid.activity == nil && !invalid.shouldClear, "无法解析的载荷视为无事发生")

        // BotActivityBridge 原子读写与清理
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bridge = BotActivityBridge(activityDirURL: root.appendingPathComponent("activity", isDirectory: true))
        let sample = try #require(editOutcome.activity)
        bridge.write(sample)
        #expect(bridge.load(botId: botId) == sample)
        #expect(bridge.loadAll()[botId] == sample)
        bridge.clear(botId: botId)
        #expect(bridge.load(botId: botId) == nil)

        // attachShellCommand 追加 ; exit 以便 ⌃\ 断开后自动退出 shell
        let runtime = HerdrCoreRuntime(bundledHCPath: "/usr/local/bin/herdr-core", hcCandidatePaths: [])
        #expect(runtime.attachShellCommand(forTerminal: "bot-demo").hasSuffix("attach bot-demo; exit"))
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
        #expect(leadText.contains("bot_create"))
        #expect(!memberText.contains("bot_create"))
        #expect(memberText.contains(member.memoryNamespace))

        try WorkspaceProvisioner.writeCustomInstructions("你是代码审查员", for: member, agent: plain)
        #expect(WorkspaceProvisioner.customInstructions(for: member, agent: plain) == "你是代码审查员")
        #expect(try String(contentsOfFile: member.workspacePath + "/AGENTS.md", encoding: .utf8).contains("lulubot:begin"))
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
        // MCP 表单（elicitation）字段任意，无法用一行回答填写，引导到终端处理
        let form = parse(#"{"state":"live","status":{"state":"blocked","kind":"question","msg":"MCP input: elicit"}}"#)
        #expect(form.blocked == BotBlockedPrompt(kind: .unknown, message: "MCP input: elicit"))
        #expect(parse(#"{"state":"live","status":{"state":"done"}}"#).state == .idle)
        #expect(parse(#"{"state":"live","status":null}"#).state == .running)
        #expect(parse(#"{"state":"finished","status":null}"#).state == .offline)
        #expect(parse("not json").state == .offline)
    }

    @Test("运行时：自定义数据目录用独立的 herdr 会话空间，不与默认目录的鹿鹿共用 herdr-core")
    func coreSessionNameIsolatedByHome() {
        #expect(HerdrCoreRuntime.coreSessionName(environment: [:]) == "lulubot")
        #expect(HerdrCoreRuntime.coreSessionName(environment: ["LULUBOT_HOME": ""]) == "lulubot")
        let test = HerdrCoreRuntime.coreSessionName(environment: ["LULUBOT_HOME": "/tmp/lulubot-ios-test"])
        #expect(test != "lulubot")
        #expect(test == HerdrCoreRuntime.coreSessionName(environment: ["LULUBOT_HOME": "/tmp/lulubot-ios-test"]))
        #expect(test != HerdrCoreRuntime.coreSessionName(environment: ["LULUBOT_HOME": "/tmp/other"]))
    }

    @Test("运行时：鹿鹿完全退出时停止 herdr-core（只停鹿鹿自己的会话空间，失败不重启重试）")
    func runtimeStopServerOnQuit() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        runtime.stopServer()
        #expect(logLines(log) == ["\(HerdrCoreRuntime.coreSessionName)|server stop"])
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
        #expect(logLines(log).contains("\(session)|run --bg --name bot-x --cwd \(root.path) --no-parent --label lulubot=1 -- /bin/agent --mode auto"))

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

    @Test("Bot 排序完全按给定顺序落盘；未列出的 Bot 留在末尾")
    func botArrangement() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let a = Bot(name: "A", agentId: "p", workspacePath: "/a")
        let b = Bot(name: "B", agentId: "p", workspacePath: "/b")
        let c = Bot(name: "C", agentId: "p", workspacePath: "/c")
        try store.saveBots([a, b, c])

        // 完全按给定顺序
        try store.arrangeBots(order: [b.id, a.id, c.id])
        #expect(store.loadBots().map(\.name) == ["B", "A", "C"])
        // 未列出的 Bot（如刚由 lead 新建）保留在末尾
        let d = Bot(name: "D", agentId: "p", workspacePath: "/d")
        try store.upsertBot(d)
        try store.arrangeBots(order: [a.id, c.id])
        #expect(store.loadBots().map(\.name) == ["A", "C", "B", "D"])
    }

    @Test("旧版 JSON 带 isPinned 字段时 Bot 与群聊仍能解码（字段被忽略）")
    func legacyIsPinnedJSONDecodes() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let botJSON = """
        {"id":"b1","name":"B","agentId":"p","workspacePath":"/b","herdrSessionName":"bot-b","memoryNamespace":"bot-b","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-01-01T00:00:00Z","isLead":false,"isPinned":true,"hasConversation":false}
        """
        let bot = try decoder.decode(Bot.self, from: Data(botJSON.utf8))
        #expect(bot.id == "b1")
        #expect(bot.name == "B")
        let groupJSON = """
        {"id":"g1","name":"G","memberIds":[],"createdAt":"2026-01-01T00:00:00Z","seenIds":{},"isPinned":true}
        """
        let group = try decoder.decode(BotGroup.self, from: Data(groupJSON.utf8))
        #expect(group.id == "g1")
        #expect(group.name == "G")
    }

    @Test("新建 Bot 的目录 / 会话名 / 记忆命名空间用不含名字的短 ID（改名不会对不上）；指定目录名时沿用（内置鹿鹿为 lulu）")
    func botDirectoryNaming() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, _) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)

        let first = try dispatcher.createBot(name: "New Bot", summary: nil, agentId: "plain", instructions: nil)
        let second = try dispatcher.createBot(name: "New Bot", summary: nil, agentId: "plain", instructions: nil)
        for bot in [first, second] {
            let dir = URL(fileURLWithPath: bot.workspacePath).lastPathComponent
            let idPrefix = String(bot.id.replacingOccurrences(of: "-", with: "").prefix(6))
            #expect(dir == "bot-\(idPrefix)")
            #expect(bot.herdrSessionName == dir)
            #expect(bot.memoryNamespace == dir)
            #expect(FileManager.default.fileExists(atPath: bot.workspacePath))
        }
        #expect(first.workspacePath != second.workspacePath)

        let lulu = try dispatcher.createBot(name: "鹿鹿", summary: nil, agentId: "plain", instructions: nil, directoryName: "lulu")
        #expect(URL(fileURLWithPath: lulu.workspacePath).lastPathComponent == "lulu")
        #expect(lulu.herdrSessionName == "bot-lulu")
        #expect(lulu.memoryNamespace == "bot-lulu")
    }

    @Test("协作工具：非 lead 不能管理 Bot；lead 可创建；bot_message_send 记录发起方并经 herdr 投递；reply 只能回传自己的任务")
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
        // 界面据发送方区分 Bot 消息与用户消息，显示原文不再带「来自」前缀
        #expect(task.senderBotId == member.id)
        #expect(task.userFacingPrompt == "帮我润色 README")
        #expect(task.status == .running)
        #expect(logLines(log).contains { $0.contains("|send \(writer.herdrSessionName) <lulubot task=\"\(task.id)\" from=\"bot\" bot=\"\(member.name)\">") })
        #expect(store.loadBots().first { $0.id == writer.id }?.hasConversation == true)

        await #expect(throws: BotCollaboration.Failure.self) {
            try await BotCollaboration(dispatcher: dispatcher, caller: member).reply(taskId: task.id, text: "x")
        }
        let writerTools = BotCollaboration(dispatcher: dispatcher, caller: writer)
        // 一个任务一个回复：返回明确告诉 Agent 已回传、任务完成，避免它以为没发成功而重试
        let first = try await writerTools.reply(taskId: task.id, text: "已润色")
        #expect(first.contains("任务已完成") && first.contains("Member"))
        #expect(store.loadTasks().first { $0.id == task.id }?.reply?.text == "已润色")
        // 其他 Bot 的请求再次回复：作为补充回答转交给发起方（不覆盖原回复），由发起方消化后再回复用户
        #expect(try await writerTools.reply(taskId: task.id, text: "更正：第二段有误").contains("补充"))
        #expect(store.loadTasks().first { $0.id == task.id }?.reply?.text == "已润色")
        let supplement = try #require(store.loadTasks().first { $0.botId == member.id && $0.userFacingPrompt == "更正：第二段有误" })
        #expect(supplement.senderBotId == writer.id)
        #expect(supplement.fromBotId == nil)
        #expect(logLines(log).contains { $0.contains("|send \(member.herdrSessionName) <lulubot task=\"\(supplement.id)\" from=\"bot\" bot=\"\(writer.name)\" kind=\"reply\">") })

        // 用户发起的任务再次回复：正常告知已回复过（不是报错），也不会覆盖原回复
        let fromUser = try store.writeTask(for: writer, prompt: "用户的事")
        #expect(try await writerTools.reply(taskId: fromUser.id, text: "好了").contains("任务已完成"))
        #expect(try await writerTools.reply(taskId: fromUser.id, text: "再说一遍").contains("已经回复过"))
        #expect(store.loadTasks().first { $0.id == fromUser.id }?.reply?.text == "好了")

        // 用户已停止的任务不再接收回复
        let other = try store.writeTask(for: writer, prompt: "另一件事")
        try store.updateTask(id: other.id) { $0.status = .cancelled }
        await #expect(throws: BotCollaboration.Failure.self) { try await writerTools.reply(taskId: other.id, text: "迟到的回复") }
    }

    @Test("post 带 task_id：每次调用都记一条过程回复，不结束任务；其他 Bot 的请求不记录；任务结束后拒绝")
    func postRepliesKeepTaskRunning() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let member = try dispatcher.createBot(name: "Member", summary: nil, agentId: "plain", instructions: nil)
        let writer = try dispatcher.createBot(name: "Writer", summary: nil, agentId: "plain", instructions: nil)
        let writerTools = BotCollaboration(dispatcher: dispatcher, caller: writer)

        // 用户任务：不去重，调用一次显示一条；任务照常进行，没有最终回复
        var task = try store.writeTask(for: writer, prompt: "排查崩溃")
        try store.updateTask(id: task.id) { $0.status = .running }
        let result = try await writerTools.post(taskId: task.id, text: "已定位到原因，开始改动")
        #expect(result.contains("已显示给用户") && result.contains("不要重复"))
        _ = try await writerTools.post(taskId: task.id, text: "已定位到原因，开始改动")
        task = try #require(store.loadTasks().first { $0.id == task.id })
        #expect(task.postReplies.map(\.text) == ["已定位到原因，开始改动", "已定位到原因，开始改动"])
        #expect(task.status == .running && task.reply == nil)

        // 不属于自己的任务、空文本都报错
        await #expect(throws: BotCollaboration.Failure.self) {
            try await BotCollaboration(dispatcher: dispatcher, caller: member).post(taskId: task.id, text: "x")
        }
        await #expect(throws: BotCollaboration.Failure.self) { try await writerTools.post(taskId: task.id, text: "  ") }

        // 已 reply 的任务：返回错误，不再记录
        _ = try await writerTools.reply(taskId: task.id, text: "修好了")
        await #expect(throws: BotCollaboration.Failure.self) { try await writerTools.post(taskId: task.id, text: "迟到的进展") }
        #expect(store.loadTasks().first { $0.id == task.id }?.postReplies.count == 2)

        // 其他 Bot 的请求：post 不显示、不记录、不转交，返回说明让模型不再调用
        _ = try await BotCollaboration(dispatcher: dispatcher, caller: member).sendMessage(to: "Writer", message: "帮我看看")
        let request = try #require(store.loadTasks().first { $0.botId == writer.id && $0.fromBotId == member.id })
        let sendsBefore = logLines(log).filter { $0.contains("|send ") }.count
        let botResult = try await writerTools.post(taskId: request.id, text: "开始看了")
        #expect(botResult.contains("其他 Bot 的请求不要调用 post"))
        #expect(store.loadTasks().first { $0.id == request.id }?.postReplies.isEmpty == true)
        #expect(!store.loadTasks().contains { $0.botId == member.id })
        #expect(logLines(log).filter { $0.contains("|send ") }.count == sendsBefore)
    }

    @Test("post 不带 task_id：记一条无用户消息的主动消息（待 App 完成并通知），不影响进行中的任务、不投递")
    func proactivePostCreatesStandaloneMessage() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let writer = try dispatcher.createBot(name: "Writer", summary: nil, agentId: "plain", instructions: nil)
        let tools = BotCollaboration(dispatcher: dispatcher, caller: writer)

        let running = try store.writeTask(for: writer, prompt: "排查崩溃")
        try store.updateTask(id: running.id) { $0.status = .running; $0.awaitTurnAfter = 3 }
        let before = try #require(store.loadTasks().first { $0.id == running.id })

        let result = try await tools.post(taskId: nil, text: "  早报：今天 3 个会议  ")
        #expect(result.contains("已发给用户"))
        let message = try #require(store.loadTasks().first { $0.isProactive })
        #expect(message.botId == writer.id && message.reply?.text == "早报：今天 3 个会议")
        // 以「已有回复的进行中记录」写入：App 照最终 reply 的逻辑立即完成并通知
        #expect(message.status == .running && message.fromBotId == nil && message.senderBotId == nil)
        #expect(message.prompt.isEmpty && message.attachments == nil && message.awaitTurnAfter == nil)
        #expect(store.loadTasks().first { $0.id == running.id } == before)
        #expect(logLines(log).filter { $0.contains("|send ") }.isEmpty)

        await #expect(throws: BotCollaboration.Failure.self) { try await tools.post(taskId: nil, text: " ") }
        #expect(store.loadTasks().filter(\.isProactive).count == 1)

        let labeledResult = try await tools.post(taskId: nil, text: "发现 1 条审批待办", label: "飞书轮询")
        #expect(labeledResult.contains("已发给用户"))
        let labeledMessage = try #require(store.loadTasks().first { $0.isProactive && $0.id != message.id })
        #expect(labeledMessage.label == "飞书轮询")
        #expect(labeledMessage.reply?.text == "发现 1 条审批待办")
    }

    @Test("任务记录：postReplies 以 postReplies 键持久化，主动消息标记随记录保存")
    func taskPersistsPostReplies() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let task = DispatchTask(botId: "b", botName: "B", prompt: "p")
        try store.upsertTask(task)
        try store.updateTask(id: task.id) { $0.postReplies.append(TaskReply(text: "进展")) }
        let saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: store.tasksFileURL)) as? [[String: Any]]).first
        #expect((saved?["postReplies"] as? [Any])?.count == 1 && saved?["progressReplies"] == nil)
        #expect(store.loadTasks().first?.postReplies.map(\.text) == ["进展"])

        let bot = Bot(name: "B", agentId: "p", workspacePath: "/tmp/b")
        let proactive = DispatchTask.proactiveMessage(for: bot, text: "早报")
        try store.upsertTask(proactive)
        #expect(store.loadTasks().first { $0.id == proactive.id }?.isProactive == true)
    }

    @Test("过程步骤：与上一步相同不重复记录，超出上限丢弃最早的")
    func processSteps() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let bot = Bot(name: "B", agentId: "codex", workspacePath: root.appendingPathComponent("b").path)
        let task = try store.writeTask(for: bot, prompt: "p")
        try store.appendStep(toTask: task.id, text: "读取 a.swift")
        try store.appendStep(toTask: task.id, text: "读取 a.swift")
        try store.appendStep(toTask: task.id, text: "运行 swift test")
        #expect(store.loadTasks().first?.steps.map(\.text) == ["读取 a.swift", "运行 swift test"])
        for i in 0..<DispatchTask.maxSteps { try store.appendStep(toTask: task.id, text: "步骤 \(i)") }
        let steps = try #require(store.loadTasks().first?.steps)
        #expect(steps.count == DispatchTask.maxSteps)
        #expect(steps.last?.text == "步骤 \(DispatchTask.maxSteps - 1)")
    }

    @Test("追加过程步骤返回最新任务；内存列表只合并 steps，不覆盖其他进程刚写入的回复")
    func appendStepReturnsTaskAndMergesStepsOnly() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let bot = Bot(name: "B", agentId: "codex", workspacePath: root.appendingPathComponent("b").path)
        let task = try store.writeTask(for: bot, prompt: "p")
        let updated = try #require(try store.appendStep(toTask: task.id, text: "读取 a.swift"))
        #expect(updated.steps.map(\.text) == ["读取 a.swift"])

        // 内存里已经是更新的状态（MCP 写入了回复并已刷新），晚到的步骤结果只更新 steps
        var memory = store.loadTasks()
        memory[0].reply = TaskReply(text: "完成")
        let merged = memory.mergeSteps(from: updated)
        #expect(merged)
        #expect(memory[0].steps.map(\.text) == ["读取 a.swift"])
        #expect(memory[0].reply?.text == "完成")
        // 步骤相同或任务不在列表里时不改动，避免无谓刷新
        let mergedAgain = memory.mergeSteps(from: updated)
        #expect(!mergedAgain)
        var empty: [DispatchTask] = []
        let mergedEmpty = empty.mergeSteps(from: updated)
        #expect(!mergedEmpty)
    }

    @Test("投递记录送达时的 turn 作为基线；插话沿用原 task_id、带「补充」标记并推进基线，不新建任务")
    func followUpSharesTaskAndAdvancesBaseline() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Coder", summary: nil, agentId: "plain", instructions: nil)

        try "3".write(to: root.appendingPathComponent("turn"), atomically: true, encoding: .utf8)
        let task = try store.writeTask(for: bot, prompt: "写个脚本")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        try await dispatcher.deliver(task: task, to: bot)
        #expect(store.loadTasks().first { $0.id == task.id }?.awaitTurnAfter == 3)

        try "4".write(to: root.appendingPathComponent("turn"), atomically: true, encoding: .utf8)
        let attachments = MessageAttachments(selectedText: "参考这段")
        let (updated, followUp) = try #require(try store.appendFollowUp(toTask: task.id, for: bot, prompt: "改用 Python", attachments: attachments))
        try await dispatcher.deliverFollowUp(followUp, of: updated, to: bot)

        let tasks = store.loadTasks().filter { $0.botId == bot.id }
        #expect(tasks.count == 1)
        #expect(tasks.first?.followUps.map(\.prompt) == ["改用 Python"])
        #expect(tasks.first?.awaitTurnAfter == 4)
        #expect(logLines(log).contains { $0.contains("|send \(bot.herdrSessionName) <lulubot task=\"\(task.id)\" from=\"user\" kind=\"followup\">") })

        // 本轮结束却没有 reply：同一 task_id 提醒一次，并推进基线、记下已提醒
        try "5".write(to: root.appendingPathComponent("turn"), atomically: true, encoding: .utf8)
        try await dispatcher.remindReply(for: try #require(store.loadTasks().first { $0.id == task.id }), to: bot)
        let reminded = try #require(store.loadTasks().first { $0.id == task.id })
        #expect(reminded.replyReminded)
        #expect(reminded.awaitTurnAfter == 5)
        #expect(logLines(log).contains { $0.contains("|send \(bot.herdrSessionName) <lulubot task=\"\(task.id)\" from=\"user\" kind=\"reminder\">") })
    }

    @Test("立即发送：sendNow 的补充投递后按 Agent 补键，普通补充不补键")
    func followUpSendNowPressesKeys() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        // send 回执带「发送时刻 working」：此时补键才是对的
        try "working".write(to: root.appendingPathComponent("send-status"), atomically: true, encoding: .utf8)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let agents = [
            ExternalAgent(id: "cc", name: "Claude", command: ["/usr/bin/true"], integration: .claudeCode),
            ExternalAgent(id: "cx", name: "Codex", command: ["/usr/bin/true"], integration: .codex),
            ExternalAgent(id: "pi", name: "Pi", command: ["/usr/bin/true"], integration: .pi),
            ExternalAgent(id: "agy", name: "Agy", command: ["/usr/bin/true"], integration: .agy)
        ]
        try store.saveAgents(store.loadAgents() + agents)
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)

        func startTask(agentId: String) async throws -> Bot {
            let bot = try dispatcher.createBot(name: agentId, summary: nil, agentId: agentId, instructions: nil)
            let task = try store.writeTask(for: bot, prompt: "写个脚本")
            _ = try store.updateTask(id: task.id) { $0.status = .running }
            try await dispatcher.deliver(task: task, to: bot)
            return bot
        }

        func sendFollowUp(_ bot: Bot, sendNow: Bool) async throws {
            let task = try #require(store.loadTasks().first { $0.botId == bot.id })
            let (updated, followUp) = try #require(
                try store.appendFollowUp(toTask: task.id, for: bot, prompt: "马上改", sendNow: sendNow)
            )
            try await dispatcher.deliverFollowUp(followUp, of: updated, to: bot)
        }

        let claude = try await startTask(agentId: "cc")
        try await sendFollowUp(claude, sendNow: true)
        #expect(logLines(log).contains { $0.contains("|keys \(claude.herdrSessionName) ctrl+enter") })

        let codex = try await startTask(agentId: "cx")
        try await sendFollowUp(codex, sendNow: true)
        #expect(logLines(log).contains { $0.contains("|keys \(codex.herdrSessionName) esc") })

        let pi = try await startTask(agentId: "pi")
        try await sendFollowUp(pi, sendNow: true)
        let piKeys = logLines(log)
            .filter { $0.contains("|keys \(pi.herdrSessionName) ") }
            .map { $0.components(separatedBy: "\(pi.herdrSessionName) ").last ?? "" }
        #expect(piKeys == ["esc", "enter"])

        let agy = try await startTask(agentId: "agy")
        try await sendFollowUp(agy, sendNow: true)
        #expect(!logLines(log).contains { $0.contains("|keys \(agy.herdrSessionName)") })

        let normal = try await startTask(agentId: "cc")
        try await sendFollowUp(normal, sendNow: false)
        #expect(!logLines(log).contains { $0.contains("|keys \(normal.herdrSessionName)") })
    }

    @Test("立即发送：投递时终端已空闲不补键（消息已是新一轮，补键会把这一轮吞掉）")
    func followUpSendNowSkipsKeysWhenTerminalIdle() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        try store.saveAgents(store.loadAgents() + [ExternalAgent(id: "cx", name: "Codex", command: ["/usr/bin/true"], integration: .codex)])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "cx", summary: nil, agentId: "cx", instructions: nil)
        let task = try store.writeTask(for: bot, prompt: "写个脚本")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        try await dispatcher.deliver(task: task, to: bot)

        // 终端空闲（没有 working / send-status）：消息会直接提交为新一轮，不能再补 esc
        let (updated, followUp) = try #require(try store.appendFollowUp(toTask: task.id, for: bot, prompt: "马上改", sendNow: true))
        try await dispatcher.deliverFollowUp(followUp, of: updated, to: bot)
        #expect(!logLines(log).contains { $0.contains("|keys \(bot.herdrSessionName)") })
    }

    @Test("立即发送：send 回执没有状态时用投递前查询的状态决定是否补键")
    func followUpSendNowFallsBackToPreSendStatus() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        try store.saveAgents(store.loadAgents() + [ExternalAgent(id: "cx", name: "Codex", command: ["/usr/bin/true"], integration: .codex)])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "cx", summary: nil, agentId: "cx", instructions: nil)
        let task = try store.writeTask(for: bot, prompt: "写个脚本")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        try await dispatcher.deliver(task: task, to: bot)

        // 只有 get 显示 working（send 回执不带 status）：回退到投递前查询
        try Data().write(to: root.appendingPathComponent("working"))
        let (updated, followUp) = try #require(try store.appendFollowUp(toTask: task.id, for: bot, prompt: "马上改", sendNow: true))
        try await dispatcher.deliverFollowUp(followUp, of: updated, to: bot)
        #expect(logLines(log).contains { $0.contains("|keys \(bot.herdrSessionName) esc") })
    }

    @Test("任务记录容错：旧版进程写入的缺字段记录照常读取；单条损坏只跳过该条，不清空整个历史")
    func tasksDecodeTolerantly() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        // 升级后 herdr 里的 Agent 会话不重启，其中的旧版 lulubot-mcp 会写入不带新字段的回复与任务
        let json = """
        [
          {"id":"new","botId":"b","botName":"B","prompt":"新","inboxDirPath":"","createdAt":"2026-11-29T05:00:00Z","status":"running",
           "replies":[{"text":"旧版 MCP 写的回复","createdAt":"2026-11-29T05:00:05Z"}]},
          {"id":"broken","botId":"b"},
          "截断的非对象记录",
          {"id":"old","botId":"b","botName":"B","prompt":"旧","inboxDirPath":"","createdAt":"2026-11-29T04:00:00Z","status":"completed"}
        ]
        """
        try FileManager.default.createDirectory(at: store.stateDirURL, withIntermediateDirectories: true)
        try json.write(to: store.tasksFileURL, atomically: true, encoding: .utf8)

        let tasks = store.loadTasks()
        // 缺字段与非对象的损坏记录都只跳过自己
        #expect(tasks.map(\.id) == ["new", "old"])
        // 旧版本以 replies 数组存放回复：取第一条
        #expect(tasks.first?.reply?.text == "旧版 MCP 写的回复")

        #expect(tasks.last?.reply == nil)
        #expect(tasks.last?.postReplies.isEmpty == true)

        // 之后的写入不会把历史清空
        try store.appendStep(toTask: "new", text: "读取文件")
        #expect(store.loadTasks().map(\.id) == ["new", "old"])
        #expect(store.loadTasks().first?.steps.count == 1)
    }

    @Test("App 升级后：旧版本启动的会话在空闲时换成新版本（恢复会话），工作中不打断，版本一致直接复用")
    func restartsSessionFromOldBuild() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, log) = try makeFakeHC(in: root)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "C", agentId: "codex", workspacePath: root.path)
        let runs = { logLines(log).filter { $0.contains("|run ") } }
        // 已有一个旧版本启动的会话（没有构建标签），正在工作：不打断
        FileManager.default.createFile(atPath: root.appendingPathComponent("started").path, contents: nil)
        FileManager.default.createFile(atPath: root.appendingPathComponent("working").path, contents: nil)
        try await runtime.ensureSession(for: bot, command: ["codex", "resume"], buildId: "b2")
        #expect(runs().isEmpty)

        // 空闲后：结束旧终端，带上新构建标签重新启动
        try FileManager.default.removeItem(at: root.appendingPathComponent("working"))
        try await runtime.ensureSession(for: bot, command: ["codex", "resume"], buildId: "b2")
        #expect(logLines(log).contains { $0.contains("|kill \(bot.herdrSessionName)") })
        #expect(runs().count == 1)
        #expect(runs().first?.contains("--label lulubot_build=b2") == true)

        // 同一构建启动的会话：直接复用
        try "b2".write(to: root.appendingPathComponent("build"), atomically: true, encoding: .utf8)
        try await runtime.ensureSession(for: bot, command: ["codex", "resume"], buildId: "b2")
        #expect(runs().count == 1)
    }

    @Test("本轮结束判定：turn 超过基线且空闲持续一段时间才算结束；尚未送达、仍在工作或刚空闲都不算；Agent 退出单独报告")
    func turnProgressFollowsHerdrTurn() {
        let now = Date()
        var task = DispatchTask(botId: "b", botName: "B", prompt: "p", status: .running)
        let idleLong = BotRuntimeStatus(state: .idle, turn: 4, statusSince: now.addingTimeInterval(-5))

        // 还没送达（没有基线）
        #expect(task.turnProgress(with: idleLong, now: now) == .inProgress)
        // 还没送达时启动中的终端退出（如恢复会话失败、随后改为全新启动）：交给投递流程处理，不判失败
        #expect(task.turnProgress(with: BotRuntimeStatus(state: .offline, exitCode: 1), now: now) == .inProgress)

        task.awaitTurnAfter = 3
        // 刚送进去还没开始干活：turn 没变
        #expect(task.turnProgress(with: BotRuntimeStatus(state: .idle, turn: 3, statusSince: now.addingTimeInterval(-5)), now: now) == .inProgress)
        #expect(task.turnProgress(with: BotRuntimeStatus(state: .working, turn: 3), now: now) == .inProgress)
        // 离开 working 进入提问 / 授权：turn 会变，但没有结束
        #expect(task.turnProgress(with: BotRuntimeStatus(state: .blocked, turn: 4), now: now) == .inProgress)
        // 刚回到空闲：再等一会，防止两轮之间的短暂空闲
        let justIdle = BotRuntimeStatus(state: .idle, turn: 4, statusSince: now.addingTimeInterval(-0.5))
        guard case .settling(let remaining) = task.turnProgress(with: justIdle, now: now) else {
            Issue.record("刚空闲应处于确认期"); return
        }
        #expect(abs(remaining - (DispatchTask.turnSettleSeconds - 0.5)) < 0.01)
        #expect(task.turnProgress(with: idleLong, now: now) == .ended)
        // Agent 进程退出
        #expect(task.turnProgress(with: BotRuntimeStatus(state: .offline, exitCode: 1), now: now) == .agentExited)
        // 只是查询失败（没有退出信息）时不误判
        #expect(task.turnProgress(with: .offline, now: now) == .inProgress)
        // Agent 以报错结束本轮（如 agy 用量耗尽）：立即失败并带上 Agent 的原话
        let quota = HerdrCoreRuntime.parseTerminalRecord(Data(#"{"state":"live","turn":4,"status":{"app":"antigravity","state":"error","msg":"Individual quota reached."}}"#.utf8))
        #expect(quota.errorMessage == "Individual quota reached.")
        #expect(task.turnProgress(with: quota, now: now) == .failed("Individual quota reached."))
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

    @Test("代为确认启动信任提示期间标记为自动处理中，结束后回调终端名以便重新判定是否通知")
    func marksAutoConfirmingDuringStartupTrust() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let (hc, _) = try makeFakeHC(in: root)
        FileManager.default.createFile(atPath: root.appendingPathComponent("trust").path, contents: nil)
        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "C", agentId: "claude-code", workspacePath: root.path)
        let ended = NamesBox()
        runtime.onAutoConfirmEnded = { name in ended.append(name) }

        let observer = Task {
            // 信任提示出现后、按键前（等待提示稳定期间）应处于自动处理中
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent("started").path) {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(300))
            return runtime.isAutoConfirming("bot-c")
        }
        try await runtime.ensureSession(for: bot, command: ["/bin/claude"], trustPrompt: ExternalAgent.claudeCode.startupTrustPrompt)
        #expect(try await observer.value)
        #expect(!runtime.isAutoConfirming("bot-c"))
        #expect(ended.names == ["bot-c"])
    }

    @Test("阻塞提醒：同一次阻塞只提醒一次；代为确认期间不提醒，确认失败（仍阻塞）后才提醒")
    func blockedAlertTracker() {
        var tracker = BlockedAlertTracker()
        func alert(_ terminal: String, _ status: BotRuntimeStatus, auto: Bool = false, now: Date = Date()) -> Bool {
            tracker.shouldAlert(terminal: terminal, status: status, autoConfirming: auto, now: now)
        }
        let question = BotRuntimeStatus(state: .blocked, blocked: BotBlockedPrompt(kind: .question, message: nil))
        #expect(!alert("a", question, auto: true))
        #expect(alert("a", question))
        #expect(!alert("a", question))
        #expect(!alert("a", BotRuntimeStatus(state: .idle)))
        #expect(alert("a", question))
        #expect(alert("b", question))
    }

    @Test("阻塞提醒：Agent 自己在等待的登录（auth）宽限期内不提醒，到期仍阻塞才提醒并给出复查时间")
    func blockedAlertTrackerAuthGrace() {
        var tracker = BlockedAlertTracker()
        func alert(_ terminal: String, _ status: BotRuntimeStatus, auto: Bool = false, now: Date = Date()) -> Bool {
            tracker.shouldAlert(terminal: terminal, status: status, autoConfirming: auto, now: now)
        }
        let now = Date()
        var auth = BotRuntimeStatus(state: .blocked, blocked: BotBlockedPrompt(kind: .auth, message: "Signing in"))
        auth.statusSince = now.addingTimeInterval(-5)
        #expect(!alert("a", auth, now: now))
        #expect(BlockedAlertTracker.recheckDelay(for: auth, now: now) == BlockedAlertTracker.selfResolvingGrace - 5)
        let later = now.addingTimeInterval(BlockedAlertTracker.selfResolvingGrace)
        #expect(alert("a", auth, now: later))
        #expect(BlockedAlertTracker.recheckDelay(for: auth, now: later) == nil)
        // 宽限期内自行恢复：始终不提醒
        #expect(!alert("b", auth, now: now))
        #expect(!alert("b", BotRuntimeStatus(state: .idle), now: now))
    }

    @Test("herdr 报错展示给用户时只保留可读信息，不暴露完整命令")
    func readableRuntimeErrors() {
        let finished = RuntimeExecutionError.commandFailed("/x/herdr-core send bot-a [lulubot-inbox task=1] 很长的消息", 11,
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
          send)
            [ "$(cat '\(root.path)/state')" = live ] || { echo '{"error":{"kind":"finished"}}' >&2; exit 11; }
            printf '%s\\n' "$3" > '\(root.path)/last_sent' ;;
          read)
            cat '\(root.path)/last_sent' 2>/dev/null || true ;;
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
        let task = try store.writeTask(for: bot, prompt: "hi")

        try await dispatcher.deliver(task: task, to: bot)
        let runs = logLines(log).filter { $0.hasPrefix("run ") }
        #expect(runs.count == 2)
        #expect(runs.last?.contains("--session-id") == true)
        #expect(logLines(log).contains { $0.hasPrefix("send ") })
    }

    @Test("投递时终端恰好在状态检查之后退出：重新拉起会话后再投递一次")
    func dispatchRetriesAfterTerminalFinished() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let hc = root.appendingPathComponent("fake-hc")
        // 首次 send 时终端才真正退出（模拟 codex 优雅退出慢：查状态时还是 live），重新 run 后恢复
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          run) echo live > '\(root.path)/state' ;;
          get)
            [ -f '\(root.path)/state' ] || { echo 'no such terminal' >&2; exit 1; }
            if [ "$(cat '\(root.path)/state')" = live ]; then
              echo '{"state":"live","status":{"state":"idle","app":"x"}}'
            else
              echo '{"state":"finished","exit_code":0}'
            fi ;;
          send)
            if [ ! -f '\(root.path)/sent_once' ]; then
              touch '\(root.path)/sent_once'
              echo finished > '\(root.path)/state'
              echo '{"error":{"hint":"hc read t1b","kind":"finished","message":"t1b has finished"}}' >&2
              exit 11
            fi
            printf '%s\\n' "$3" > '\(root.path)/last_sent'
            printf '{"sent":true,"turn":7}\\n' ;;
          read) cat '\(root.path)/last_sent' 2>/dev/null || true ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let agent = ExternalAgent(id: "fake", name: "Fake", command: ["/bin/echo", "{bot_id}"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [agent])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "R", summary: nil, agentId: "fake", instructions: nil)
        let task = try store.writeTask(for: bot, prompt: "hi")

        try await dispatcher.deliver(task: task, to: bot)
        #expect(logLines(log).filter { $0.hasPrefix("run ") }.count == 2)
        #expect(logLines(log).filter { $0.hasPrefix("send ") }.count == 2)
        #expect(store.loadTasks().first { $0.id == task.id }?.awaitTurnAfter == 7)
    }

    @Test("投递失败只在 Agent 已退出时重试一次，其他错误直接抛出")
    func dispatchDoesNotRetryOtherFailures() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          run) : ;;
          get) echo '{"state":"live","status":{"state":"idle","app":"x"}}' ;;
          send) echo '{"error":{"kind":"invalid_params","message":"bad name"}}' >&2; exit 6 ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let agent = ExternalAgent(id: "fake", name: "Fake", command: ["/bin/echo", "{bot_id}"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [agent])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "R", summary: nil, agentId: "fake", instructions: nil)
        let task = try store.writeTask(for: bot, prompt: "hi")

        await #expect(throws: RuntimeExecutionError.self) {
            try await dispatcher.deliver(task: task, to: bot)
        }
        #expect(logLines(log).filter { $0.hasPrefix("send ") }.count == 1)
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

    @Test("任何名字（中文、emoji、超长、重名）的 Bot 都生成 herdr 合法且唯一的终端名（a-z 0-9 - _ .，≤32）")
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
        #expect(Set(sessions).count == sessions.count)
    }

    @Test("render blocking：卡片写入 surfaces.json，用户作答后返回动作并保留记录；用户取消时告知 Agent")
    func renderCardBlockingRoundTrip() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Writer", summary: nil, agentId: "codex", instructions: nil)
        let tools = BotCollaboration(dispatcher: dispatcher, caller: bot)
        let components: [[String: A2UIValue]] = [
            ["id": .string("root"), "component": .string("Column"), "children": .array([.string("label"), .string("btn")])],
            ["id": .string("label"), "component": .string("Text"), "text": .string("发到哪个频道？")],
            ["id": .string("btn"), "component": .string("Button"), "child": .string("btn_text"), "action": .object(["event": .object(["name": .string("confirm")])])],
            ["id": .string("btn_text"), "component": .string("Text"), "text": .string("确认")]
        ]

        async let reply = tools.renderCard(
            title: "选择频道",
            mode: .blocking,
            components: components,
            data: ["channel": .string("#release")],
            pollInterval: .milliseconds(20),
            timeout: .seconds(5)
        )
        var pending: BotSurface?
        for _ in 0..<100 where pending == nil {
            try await Task.sleep(for: .milliseconds(20))
            pending = store.loadSurfaces().first { $0.botId == bot.id && $0.status == .active }
        }
        let surface = try #require(pending)
        #expect(surface.mode == .blocking)
        #expect(surface.title == "选择频道")
        _ = try store.updateSurface(id: surface.id) { current in
            current.status = .resolved
            current.data = ["channel": .string("#general")]
            current.lastAction = SurfaceActionRecord(name: "confirm", data: ["channel": .string("#general")])
        }
        let text = try await reply
        #expect(text.contains("\"status\":\"resolved\""))
        #expect(text.contains("\"name\":\"confirm\""))
        #expect(text.contains("#general"))
        // 已提交的 blocking 卡片应保留在 surfaces.json 以便消息流留痕
        let retained = store.surface(id: surface.id)
        #expect(retained?.status == .resolved)

        async let dismissed = tools.renderCard(
            title: "二次确认",
            mode: .blocking,
            components: components,
            pollInterval: .milliseconds(20),
            timeout: .seconds(5)
        )
        var second: BotSurface?
        for _ in 0..<100 where second == nil {
            try await Task.sleep(for: .milliseconds(20))
            second = store.loadSurfaces().first { $0.botId == bot.id && $0.status == .active }
        }
        _ = try store.updateSurface(id: try #require(second).id) { $0.status = .dismissed }
        #expect(try await dismissed.contains("用户取消了交互卡片"))
    }

    @Test("Bot 可以更新自己的名字、简介与头像（emoji 或图片，图片复制到 LuluBot 目录）")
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

    @Test("appendFollowUp 对已回复（即使仍为 running）与已完成任务返回 nil，且不写 followUps、不残留 inbox 目录")
    func appendFollowUpRejectsRepliedAndCompletedWithoutLeakingInbox() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Coder", summary: nil, agentId: "plain", instructions: nil)
        let inboxRoot = URL(fileURLWithPath: bot.workspacePath, isDirectory: true).appendingPathComponent("inbox", isDirectory: true)

        let task = try store.writeTask(for: bot, prompt: "初始问题")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        let beforeInboxEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: inboxRoot.path)) ?? [])

        // 已 setReply 但状态仍为 running（尚未被 BotEngine 收口）
        #expect(try store.setReply(toTask: task.id, text: "已回复"))
        let repliedAttempt = try store.appendFollowUp(toTask: task.id, for: bot, prompt: "迟到补充 1")
        #expect(repliedAttempt == nil)
        #expect(store.loadTasks().first { $0.id == task.id }?.followUps.isEmpty == true)
        let afterRepliedInboxEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: inboxRoot.path)) ?? [])
        #expect(afterRepliedInboxEntries == beforeInboxEntries)

        // 已 completed 的任务同样拒绝
        _ = try store.updateTask(id: task.id) { $0.status = .completed }
        let completedAttempt = try store.appendFollowUp(toTask: task.id, for: bot, prompt: "迟到补充 2")
        #expect(completedAttempt == nil)
        #expect(store.loadTasks().first { $0.id == task.id }?.followUps.isEmpty == true)
        let afterCompletedInboxEntries = Set((try? FileManager.default.contentsOfDirectory(atPath: inboxRoot.path)) ?? [])
        #expect(afterCompletedInboxEntries == beforeInboxEntries)
    }

    @Test("单聊迟到补充兜底：已有 followUp 且已 reply 后允许 post 与 reply 追加到原任务，不生成 Proactive；无 followUp 仍严格拒绝")
    func lateFollowUpFallbackAllowsPostAndReplyAndPreservesRejectionWithoutFollowUp() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let plain = ExternalAgent(id: "plain", name: "Plain", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [plain])
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Coder", summary: nil, agentId: "plain", instructions: nil)
        let tools = BotCollaboration(dispatcher: dispatcher, caller: bot)

        // 场景 1：任务先 appendFollowUp，再 reply 完成，随后 Agent 消费到迟到补充并调用 post 与 reply
        let task = try store.writeTask(for: bot, prompt: "写个脚本")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        let (_, followUp) = try #require(try store.appendFollowUp(toTask: task.id, for: bot, prompt: "顺便加个单测"))
        let firstReplyResult = try await tools.reply(taskId: task.id, text: "脚本已写好")
        #expect(firstReplyResult == "已送达用户。如还有尚未处理的补充消息，处理完后再调用一次 reply。")
        // BotStore 使用秒级 ISO8601 持久化时间，将前期时间戳前移数秒以模拟真实时序
        let earlier = Date().addingTimeInterval(-30)
        var backdated = DispatchTask(
            id: task.id,
            botId: bot.id,
            botName: bot.name,
            prompt: task.prompt,
            createdAt: earlier,
            completedAt: earlier.addingTimeInterval(10),
            status: .completed,
            reply: TaskReply(text: "脚本已写好", createdAt: earlier.addingTimeInterval(10))
        )
        backdated.followUps = [
            TaskFollowUp(id: followUp.id, prompt: followUp.prompt, createdAt: earlier.addingTimeInterval(5))
        ]
        try store.upsertTask(backdated)

        let latePostResult = try await tools.post(taskId: task.id, text: "收到补充，正在补单测")
        #expect(latePostResult == "已显示给用户。最终 reply 中不要重复已说过的内容。")

        let lateReplyResult = try await tools.reply(taskId: task.id, text: "单测已补齐")
        #expect(lateReplyResult == "补充回复已送达用户。")

        let allTasks = store.loadTasks().filter { $0.botId == bot.id }
        #expect(allTasks.count == 1)
        #expect(allTasks.allSatisfy { !$0.isProactive })
        let saved = try #require(allTasks.first { $0.id == task.id })
        // 前一条回复归入 postReplies，新回复成为正式 reply（列表预览、操作栏与引用均落在新回复上）
        #expect(saved.reply?.text == "单测已补齐")
        #expect(saved.postReplies.map(\.text) == ["脚本已写好", "收到补充，正在补单测"])

        // 核对时间线顺序：user -> followUp -> first reply(post) -> late post -> final reply，且不带 Proactive 标记
        let entries = TranscriptEntry.timeline(for: [saved])
        #expect(entries.map(\.id) == [
            "u-\(saved.id)",
            "f-\(followUp.id)",
            "p-\(saved.id)-0",
            "p-\(saved.id)-1",
            "r-\(saved.id)"
        ])
        #expect(entries.allSatisfy { !$0.task.isProactive })

        // 场景 2：无 followUps 的已完成任务保持原行为：拒绝 post、拦截重复 reply
        let plainTask = try store.writeTask(for: bot, prompt: "你好")
        _ = try store.updateTask(id: plainTask.id) { $0.status = .running }
        _ = try await tools.reply(taskId: plainTask.id, text: "你好！")
        _ = try store.updateTask(id: plainTask.id) {
            $0.status = .completed
            $0.completedAt = Date()
        }

        await #expect(throws: BotCollaboration.Failure.self) {
            _ = try await tools.post(taskId: plainTask.id, text: "多余的过程说明")
        }
        let duplicateReply = try await tools.reply(taskId: plainTask.id, text: "重复回复")
        #expect(duplicateReply == BotCollaboration.alreadyRepliedMessage)
        let savedPlain = try #require(store.loadTasks().first { $0.id == plainTask.id })
        #expect(savedPlain.postReplies.isEmpty)
    }

    @Test("主 Bot 冷启动首条消息被吞时自动补发成功；热会话复用时只发一次不走首条确认")
    func coldStartResendsSwallowedFirstMessageAndHotSessionSendsOnce() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let sends = root.appendingPathComponent("sends")
        let started = root.appendingPathComponent("started")
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          run) touch '\(started.path)' ;;
          get)
            if [ -f '\(started.path)' ]; then
              echo '{"name":"t","state":"live","status":{"state":"idle","app":"codex"},"turn":0}'
            else
              echo 'no such terminal' >&2; exit 1
            fi ;;
          send)
            n=$(wc -l < '\(sends.path)' 2>/dev/null || echo 0)
            n=$((n + 1))
            echo "$n" >> '\(sends.path)'
            # 第 1 次 send 被 TUI 吞掉；第 2 次（补发）才真正被接收并回显
            if [ "$n" -eq 2 ]; then
              printf '%s\\n' "$3" > '\(root.path)/echo'
            fi
            printf '{"sent":true,"turn":%d}\\n' "$n" ;;
          read)
            if [ -f '\(root.path)/echo' ]; then
              cat '\(root.path)/echo'
            else
              echo 'codex>'
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let store = BotStore(rootURL: root.appendingPathComponent("home"))
        try store.bootstrap()
        let codex = ExternalAgent(id: "fake-codex", name: "Fake Codex", command: ["/usr/bin/true"], integration: .codex)
        try store.saveAgents(store.loadAgents() + [codex])
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = try dispatcher.createBot(name: "CodexBot", summary: nil, agentId: "fake-codex", instructions: nil)

        // 1. 冷启动首条任务：第 1 次被吞后自动补发，第 2 次确认送达，基线记录第 2 次回执 turn
        let firstTask = try store.writeTask(for: bot, prompt: "你好 Codex")
        _ = try store.updateTask(id: firstTask.id) { $0.status = .running }
        try await dispatcher.deliver(task: firstTask, to: bot)
        #expect(logLines(log).filter { $0.hasPrefix("send ") }.count == 2)
        #expect(store.loadTasks().first { $0.id == firstTask.id }?.awaitTurnAfter == 2)

        // 2. 热会话：复用存活会话，只发一次且不再读取屏幕做首条确认
        let readsBeforeHot = logLines(log).filter { $0.hasPrefix("read ") }.count
        let hotTask = try store.writeTask(for: bot, prompt: "第二条消息")
        _ = try store.updateTask(id: hotTask.id) { $0.status = .running }
        try await dispatcher.deliver(task: hotTask, to: bot)
        try await dispatcher.deliverDirectMessage("定时触发消息", to: bot)
        #expect(logLines(log).filter { $0.hasPrefix("send ") }.count == 4)
        #expect(logLines(log).filter { $0.hasPrefix("read ") }.count == readsBeforeHot)
    }

    @Test("未上报状态的 .running 终端满启动等待后，若屏幕仍空白则继续等待直到有非空白渲染")
    func waitUntilReadyWaitsForRenderedOutputWhenUnreported() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let log = root.appendingPathComponent("hc.log")
        let started = root.appendingPathComponent("started")
        let reads = root.appendingPathComponent("reads")
        let hc = root.appendingPathComponent("fake-hc")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> '\(log.path)'
        case "$1" in
          run) touch '\(started.path)' ;;
          get)
            if [ -f '\(started.path)' ]; then
              echo '{"name":"t","state":"live","status":null}'
            else
              echo 'no such terminal' >&2; exit 1
            fi ;;
          read)
            r=$(wc -l < '\(reads.path)' 2>/dev/null || echo 0)
            r=$((r + 1))
            echo "$r" >> '\(reads.path)'
            if [ "$r" -lt 3 ]; then
              printf '   \\n\\n'
            else
              echo 'codex> ready'
            fi ;;
        esac
        """
        try script.write(to: hc, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hc.path)

        let runtime = HerdrCoreRuntime(bundledHCPath: hc.path, hcCandidatePaths: [])
        let bot = Bot(name: "Codex", agentId: "codex", workspacePath: root.path, herdrSessionName: "bot-codex-wait")

        let didStartFirst = try await runtime.ensureSession(for: bot, command: ["/usr/bin/true"])
        #expect(didStartFirst == true)
        let readCount = try String(contentsOf: reads, encoding: .utf8).split(separator: "\n").count
        #expect(readCount == 3)

        let didStartSecond = try await runtime.ensureSession(for: bot, command: ["/usr/bin/true"])
        #expect(didStartSecond == false)
    }
}

/// 跨线程收集回调参数（测试用）
private final class NamesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var names: [String] { lock.withLock { storage } }
    func append(_ name: String) { lock.withLock { storage.append(name) } }
}
