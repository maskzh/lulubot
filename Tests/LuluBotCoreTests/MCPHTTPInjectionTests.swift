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

    @Test("Claude Code：lulubot 写成带令牌的 HTTP 条目，memory 仍是 stdio")
    func claudeCode() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = Bot(name: "C", agentId: "claude-code", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .claudeCode, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let servers = try servers(in: root.appendingPathComponent("ws/.mcp.json"))
        #expect(servers["lulubot"]?["type"] as? String == "http")
        #expect(servers["lulubot"]?["url"] as? String == "http://127.0.0.1:7789/mcp/\(bot.id)")
        #expect((servers["lulubot"]?["headers"] as? [String: String])?["Authorization"] == "Bearer t0ken")
        #expect(servers["lulubot"]?["command"] == nil)
        #expect(servers["memory"]?["args"] as? [String] == ["memory"])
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
    }

    @Test("agy：插件里的 HTTP 地址字段为 serverUrl")
    func agy() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = Bot(name: "G", agentId: "agy", workspacePath: root.appendingPathComponent("ws").path)
        try WorkspaceProvisioner.prepareWorkspace(for: bot, agent: .agy, helpers: helpers, sharedMCPs: [], sharedSkillsDir: root)

        let lulubot = try servers(in: root.appendingPathComponent("ws/.agents/plugins/lulubot/mcp_config.json"))["lulubot"]
        #expect(lulubot?["serverUrl"] as? String == access.url(botId: bot.id))
        #expect((lulubot?["headers"] as? [String: String])?["Authorization"] == "Bearer t0ken")
    }

    @Test("Codex：启动参数给出地址与请求头，不再给启动命令")
    func codex() {
        let bot = Bot(name: "X", agentId: "codex", workspacePath: "/tmp/ws")
        let argv = ExternalAgent.codex.launchCommand(for: bot, helpers: helpers)
        #expect(argv.contains("mcp_servers.lulubot.url=\"\(access.url(botId: bot.id))\""))
        #expect(argv.contains("mcp_servers.lulubot.http_headers={\"Authorization\"=\"Bearer t0ken\"}"))
        #expect(!argv.contains { $0.hasPrefix("mcp_servers.lulubot.command=") })
        #expect(argv.contains { $0.hasPrefix("mcp_servers.memory.command=") })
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
