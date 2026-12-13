import Foundation
import Testing
@testable import LuluBotCore

@Suite("lulubot 工具走 server 的本机 HTTP 入口（各会话共用，不再每个会话一个进程）")
struct MCPHTTPInjectionTests {
    private let access = MCPHTTPAccess(port: 7789, token: "t0ken")
    private var helpers: LuluBotHelpers {
        LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory", mcpHTTP: access)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-mcp-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func servers(in url: URL) throws -> [String: [String: Any]] {
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        return config?["mcpServers"] as? [String: [String: Any]] ?? [:]
    }

    @Test("Claude Code：lulubot 写成带令牌的 HTTP 条目，记忆工具已并入，不再单独注入 memory")
    func claudeCode() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = Bot(name: "C", agentId: "claude-code", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .claudeCode, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let servers = try servers(in: root.appendingPathComponent("ws/.mcp.json"))
        #expect(servers["lulubot"]?["type"] as? String == "http")
        #expect(servers["lulubot"]?["url"] as? String == "http://127.0.0.1:7789/mcp/\(bot.id)")
        #expect((servers["lulubot"]?["headers"] as? [String: String])?["Authorization"] == "Bearer t0ken")
        // 会话标识由启动时的环境变量展开，server 据此认出定时任务后台会话
        #expect((servers["lulubot"]?["headers"] as? [String: String])?[MCPHTTPAccess.sessionHeaderName] == "${LULUBOT_SESSION_KEY:-}")
        #expect(servers["lulubot"]?["command"] == nil)
        #expect(servers["memory"] == nil)
    }

    @Test("Pi：HTTP 条目照样直接暴露工具、放宽超时")
    func pi() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = Bot(name: "P", agentId: "pi", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .pi, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let lulubot = try servers(in: root.appendingPathComponent("ws/.pi/mcp.json"))["lulubot"]
        #expect(lulubot?["type"] as? String == "http")
        #expect(lulubot?["url"] as? String == access.url(botId: bot.id))
        #expect(lulubot?["exposure"] as? String == "direct")
        #expect(lulubot?["timeout"] as? Int == 1800)
        #expect((lulubot?["headers"] as? [String: String])?[MCPHTTPAccess.sessionHeaderName] == "${LULUBOT_SESSION_KEY}")
    }

    @Test("agy：配置不展开环境变量，lulubot 改用 stdio 进程（继承会话环境，自己带上会话标识）")
    func agy() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = Bot(name: "G", agentId: "agy", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .agy, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let lulubot = try servers(in: root.appendingPathComponent("ws/.agents/plugins/lulubot/mcp_config.json"))["lulubot"]
        #expect(lulubot?["serverUrl"] == nil)
        #expect(lulubot?["command"] as? String == "/opt/lulubot-mcp")
        #expect((lulubot?["env"] as? [String: String])?["LULUBOT_BOT_ID"] == bot.id)
    }

    @Test("Codex：启动参数给出地址与请求头，不再给启动命令")
    func codex() {
        let bot = Bot(name: "X", agentId: "codex", workspacePath: "/tmp/ws")
        let argv = ExternalAgent.codex.launchCommand(for: bot, helpers: helpers)
        #expect(argv.contains("mcp_servers.lulubot.url=\"\(access.url(botId: bot.id))\""))
        #expect(argv.contains("mcp_servers.lulubot.http_headers={\"Authorization\"=\"Bearer t0ken\",\"\(MCPHTTPAccess.sessionHeaderName)\"=\"\(bot.herdrSessionName)\"}"))
        #expect(!argv.contains { $0.hasPrefix("mcp_servers.lulubot.command=") })
        #expect(!argv.contains { $0.hasPrefix("mcp_servers.memory.") })
    }

    @Test("定时任务后台会话：Agent 可单独指定，MCP 请求带上后台会话标识")
    func scheduleSessionAgentAndHeader() {
        var bot = Bot(name: "X", agentId: "claude-code", workspacePath: "/tmp/ws")
        let schedule = BotSchedule(id: "sched-x-0001", botId: bot.id, name: "x", kind: .cron(expression: "* * * * *"), prompt: "p")
        #expect(bot.scheduleSession(for: schedule, hasConversation: false).agentId == "claude-code")
        bot.scheduleAgentId = "codex"
        let session = bot.scheduleSession(for: schedule, hasConversation: false)
        #expect(session.agentId == "codex")
        #expect(bot.agentId == "claude-code")
        let argv = ExternalAgent.codex.launchCommand(for: session, helpers: helpers)
        #expect(argv.contains { $0.contains("\"\(MCPHTTPAccess.sessionHeaderName)\"=\"\(session.herdrSessionName)\"") })
    }

    @Test("MCP 调用方：定时任务后台会话按白名单开放工具组（排除定时任务、卡片与协作），主会话与群会话不受影响")
    func scheduleSessionCallerUsesWhitelist() {
        var bot = Bot(name: "X", agentId: "claude-code", workspacePath: "/tmp/ws")
        let schedKey = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: "sched-x-0001")
        let sched = bot.mcpCaller(sessionKey: schedKey)
        #expect(BotToolGroup.allCases.filter { sched.isToolGroupEnabled($0) } == [.core, .artifacts, .subagents, .memory, .appleServices])
        // 白名单与 Bot 自身开关取交集：Bot 关掉的能力在后台会话里也关
        bot = bot.togglingToolGroup(.subagents, enabled: false)
        let restricted = bot.mcpCaller(sessionKey: schedKey)
        #expect(!restricted.isToolGroupEnabled(.subagents))
        #expect(restricted.isToolGroupEnabled(.memory))
        #expect(bot.mcpCaller(sessionKey: nil) == bot)
        #expect(bot.mcpCaller(sessionKey: "") == bot)
        #expect(bot.mcpCaller(sessionKey: bot.herdrSessionName) == bot)
        #expect(bot.mcpCaller(sessionKey: Bot.groupSessionName(base: bot.herdrSessionName, groupId: "g1")) == bot)
    }

    @Test("server 没起本机入口时退回 stdio")
    func fallsBackToStdio() {
        let stdio = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: nil)
        #expect(stdio.mcpServers(botId: "b1")["lulubot"] == MCPServerSpec(command: "/opt/lulubot-mcp", args: ["serve"], env: ["LULUBOT_BOT_ID": "b1"]))
    }

    @Test("访问令牌首次生成后持久保存（仅本人可读），重启后不变")
    func tokenPersists() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try MCPHTTPAccess.loadOrCreateToken(in: root)
        #expect(first.count == MCPHTTPAccess.tokenByteCount * 2)
        #expect(try MCPHTTPAccess.loadOrCreateToken(in: root) == first)
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(MCPHTTPAccess.tokenFileName).path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
    }
}
