import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("server 的本机 MCP 入口（Streamable HTTP）")
struct MCPHTTPTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: nil)

    private struct Fixture {
        let server: EngineServer
        let access: MCPHTTPAccess
        let bot: Bot
        let cleanup: () -> Void
    }

    private func start() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test", mcpPort: 0)
        try server.start()
        let access = try #require(server.engine.dispatcher.helpers.mcpHTTP)
        return Fixture(server: server, access: access, bot: bot) {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(atPath: socketURL.path + ".lock")
        }
    }

    private func post(
        _ fixture: Fixture,
        _ body: String,
        botId: String? = nil,
        authorized: Bool = true,
        headers: [String: String] = [:]
    ) async throws -> (status: Int, contentType: String, body: String) {
        var request = URLRequest(url: URL(string: fixture.access.url(botId: botId ?? fixture.bot.id))!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if authorized { request.setValue(fixture.access.authorization, forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (http.statusCode, http.value(forHTTPHeaderField: "Content-Type") ?? "", String(decoding: data, as: UTF8.self))
    }

    @Test("起入口后工作区改按 HTTP 注入；initialize / tools/list 直接回 JSON，带上 Bot 的说明与工具")
    func listsTools() async throws {
        let fixture = try start()
        defer { fixture.cleanup() }
        #expect(fixture.server.engine.dispatcher.helpers.mcpServers(botId: fixture.bot.id)["lulubot"]?.url == fixture.access.url(botId: fixture.bot.id))

        let initialize = try await post(fixture, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
        #expect(initialize.status == 200)
        #expect(initialize.contentType == "application/json")
        #expect(initialize.body.contains(#""protocolVersion":"2025-06-18""#))
        #expect(initialize.body.contains(#""instructions""#))

        let list = try await post(fixture, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        #expect(list.status == 200)
        #expect(list.body.contains(#""name":"list_bots""#))
    }

    @Test("tools/call 用 SSE 回应，以调用方 Bot 的身份在 server 内执行")
    func callsToolOverSSE() async throws {
        let fixture = try start()
        defer { fixture.cleanup() }
        let call = try await post(fixture, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_bots","arguments":{}}}"#)
        #expect(call.status == 200)
        #expect(call.contentType == "text/event-stream")
        let data = try #require(call.body.split(separator: "\n").first { $0.hasPrefix("data: ") }?.dropFirst("data: ".count))
        let message = try #require(try JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any])
        #expect(message["id"] as? Int == 3)
        let result = try #require(message["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == false)
    }

    @Test("缺令牌 401、浏览器发起（带 Origin）403、未知 Bot 404、通知 202")
    func rejectsAndAcknowledges() async throws {
        let fixture = try start()
        defer { fixture.cleanup() }
        let ping = #"{"jsonrpc":"2.0","id":4,"method":"ping"}"#
        #expect(try await post(fixture, ping, authorized: false).status == 401)
        #expect(try await post(fixture, ping, headers: ["Origin": "https://evil.example"]).status == 403)
        #expect(try await post(fixture, ping, botId: "nobody").status == 404)
        #expect(try await post(fixture, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).status == 202)
    }
}
