import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("远程连接：WebSocket 握手、事件补发与文件存取")
struct RemoteConnectionTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 临时数据目录 + 一个 Bot + 同时监听 unix socket 与本机随机端口 WebSocket 的 server
    private func makeServer() throws -> (EngineServer, Bot, EngineEndpoint, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let server = EngineServer(
            engine: BotEngine(store: store, dispatcher: dispatcher),
            socketURL: socketURL,
            build: "test",
            listenAddress: ("127.0.0.1", 0)
        )
        try server.start()
        let endpoint = EngineEndpoint.webSocket(host: "127.0.0.1", port: try #require(server.webSocketPort))
        return (server, bot, endpoint, {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
        })
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<150 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("远程 App 经 WebSocket 握手并拿到快照，之后收到事件")
    func remoteAppReceivesSnapshotAndEvents() async throws {
        let (server, bot, endpoint, cleanup) = try makeServer()
        defer { cleanup() }
        var snapshotBots: [String] = []
        var toasts: [String] = []
        let app = EngineClient(endpoint: endpoint, kind: .app)
        app.onSnapshot = { snapshotBots = $0.bots.map(\.id) }
        app.onEvent = { if case .toast(let text) = $0 { toasts.append(text) } }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        #expect(snapshotBots == [bot.id])
        server.engine.onEvent?(.toast("远程"))
        try await waitUntil { toasts == ["远程"] }
        #expect(toasts == ["远程"])
    }

    @Test("全新机器上数据目录还不存在时也能启动监听")
    func startsWithoutDataDirectory() async throws {
        let root = URL(fileURLWithPath: "/tmp/lulubot-fresh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let dispatcher = BotDispatcher(store: store, runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []), helpers: helpers)
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: EngineProtocol.socketURL(store: store), build: "test")
        try server.start()
        let client = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        client.start()
        #expect(await client.waitUntilReady(timeout: .seconds(3)))
    }

    @Test("事件位置补不上（server 换了进程或已丢弃）时返回 nil")
    func eventLogRejectsUnknownCursor() throws {
        var log = EventLog(byteBudget: 200)
        for index in 0..<10 { _ = log.append(.toast("事件 \(index)")) }
        #expect(log.events(after: EventCursor(epoch: "other", seq: 9)) == nil)
        #expect(log.events(after: EventCursor(epoch: log.epoch, seq: 0)) == nil)
        #expect(log.events(after: log.cursor) == [])
        #expect(log.events(after: EventCursor(epoch: log.epoch, seq: 9))?.count == 1)
    }

    @Test("远程上传的文件落在 server 的上传目录，并能按块读回")
    func uploadAndReadFile() async throws {
        let (server, _, endpoint, cleanup) = try makeServer()
        defer { cleanup() }
        let client = EngineClient(endpoint: endpoint, kind: .tool)
        client.start()
        #expect(await client.waitUntilReady(timeout: .seconds(3)))

        let local = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-upload-\(UUID().uuidString).bin")
        let content = Data((0..<(EngineClient.fileChunkSize + 1000)).map { UInt8(truncatingIfNeeded: $0) })
        try content.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }

        let path = try await client.upload(fileURL: local)
        #expect(path.hasPrefix(server.uploadsURL.path))
        #expect(path.hasSuffix(local.lastPathComponent))
        #expect(try await client.readFile(path: path) == content)
    }
}
