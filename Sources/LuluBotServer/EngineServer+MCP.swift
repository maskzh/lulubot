import Foundation
import LuluBotCore
import LuluBotKit

/// lulubot MCP：调用方识别、工具清单（含记忆工具）、本机 HTTP 入口与工具执行
extension EngineServer {
    /// 识别调用方 Bot 并给出工具清单与说明
    func mcpSession(botId: String?, cwds: [String], sessionKey: String? = nil) -> MCPSession? {
        guard let caller = engine.resolveCaller(botId: botId, cwds: cwds)?.mcpCaller(sessionKey: sessionKey) else { return nil }
        let toolbox = MCPToolbox(
            caller: caller,
            dispatcher: engine.dispatcher,
            agentIds: engine.agents.map(\.id),
            artifactBaseURL: artifactLocalBaseURL
        ) { _ in "" }
        return MCPSession(caller: caller, instructions: toolbox.instructions, tools: toolbox.listingJSON)
    }

    /// 起本机 MCP 入口：成功后 Bot 工作区改按 HTTP 注入 lulubot 工具；端口被占或令牌写不了时保持每个会话一个 stdio 进程
    func startMCPListener() {
        guard let mcpPort else { return }
        do {
            let token = try MCPHTTPAccess.loadOrCreateToken(in: engine.store.runDirURL)
            let listener = try MCPHTTPHandler.bind(port: mcpPort, token: token) { [weak self] botId, sessionKey, body in
                await self?.respondMCP(botId: botId, sessionKey: sessionKey, body: body)
            }
            mcpListener = listener
            guard let port = listener.localAddress?.port else { return }
            engine.dispatcher.helpers.mcpHTTP = MCPHTTPAccess(port: port, token: token)
        } catch {
            print("本机 MCP 入口启动失败，改用每个会话一个 lulubot-mcp：\(error.localizedDescription)")
        }
    }

    /// - sessionKey：请求头带来的会话标识，定时任务后台会话只开放核心通信工具
    func respondMCP(botId: String, sessionKey: String? = nil, body: Data) async -> Data? {
        guard let session = mcpSession(botId: botId, cwds: [], sessionKey: sessionKey) else { return nil }
        let mcp = MCPProtocol(name: "lulubot", instructions: session.instructions, toolsJSON: session.tools) { [weak self] name, arguments in
            guard let self else { throw ToolError("lulubot-server 正在退出") }
            return try await self.callTool(botId: session.caller.id, sessionKey: sessionKey, tool: name, arguments: arguments)
        }
        return await mcp.respond(to: body)
    }

    func callTool(botId: String, sessionKey: String? = nil, tool: String, arguments: String) async throws -> String {
        guard let caller = engine.bots.first(where: { $0.id == botId })?.mcpCaller(sessionKey: sessionKey) else {
            throw ToolError("找不到 Bot：\(botId)")
        }
        let dispatcher = engine.dispatcher
        let agentIds = engine.agents.map(\.id)
        let artifactBaseURL = artifactLocalBaseURL
        let invokeMac: @Sendable (SystemActionRequest) async throws -> String = { [weak self] request in
            guard let self else { throw ToolError("lulubot-server 正在退出") }
            return try await self.invokeMac(request)
        }
        return try await Task.detached {
            try await MCPToolbox(
                caller: caller,
                dispatcher: dispatcher,
                agentIds: agentIds,
                artifactBaseURL: artifactBaseURL,
                invokeMac: invokeMac
            )
                .call(tool, arguments: arguments)
        }.value
    }
}
