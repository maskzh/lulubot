import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("lulubot-server 协议往返")
struct EngineServerTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    @Test("旧版客户端的 arrangeRail 请求带 pinned 字段时仍能解码（忽略该字段）")
    func legacyArrangeRailRequestDecodes() throws {
        let json = #"{"arrangeRail":{"_0":["a","b"],"pinned":["a"]}}"#
        let request = try JSONDecoder().decode(EngineRequest.self, from: Data(json.utf8))
        guard case .arrangeRail(let order) = request else {
            Issue.record("应解码为 arrangeRail")
            return
        }
        #expect(order == ["a", "b"])
    }

    @Test("socket 文件被删掉（两个客户端同时拉起 server 的竞态）时，仍不能再起第二个 server")
    func secondServerRefusedWhenSocketFileMissing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(atPath: socketURL.path + ".lock")
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        try server.start()
        try FileManager.default.removeItem(at: socketURL)
        #expect(throws: EngineServer.ServerError.self) {
            try EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test").start()
        }
    }

    @Test("客户端连上即拿到快照；发消息后收到新任务事件；同一路径不能再起第二个 server")
    func roundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        // unix socket 路径长度有上限，放在短路径下
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        try server.start()
        #expect(throws: EngineServer.ServerError.self) {
            try EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test").start()
        }

        let client = EngineClient(socketURL: socketURL, serverURL: nil)
        var latestTasks: [DispatchTask] = []
        client.onEvent = { event in
            switch event {
            case .tasks(let tasks): latestTasks = tasks
            case .tasksChanged(let delta): latestTasks = delta.applied(to: latestTasks)
            default: break
            }
        }
        let snapshot = await withCheckedContinuation { continuation in
            client.onSnapshot = { snapshot in
                latestTasks = snapshot.tasks
                continuation.resume(returning: snapshot)
            }
            client.start()
        }
        #expect(snapshot.bots.map(\.id) == [bot.id])

        try await client.request(.dispatchUserMessage(bot, prompt: "看一下", displayPrompt: "看一下", segments: nil, context: ContextEnvelope()))
        for _ in 0..<50 where latestTasks.isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(latestTasks.first?.displayPrompt == "看一下")

        // server 端的失败原样抛给客户端
        await #expect(throws: EngineClient.ClientError.self) {
            try await client.request(.createGroup(name: "空群", memberIds: []))
        }
    }
}
