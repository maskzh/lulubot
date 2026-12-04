import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("远程连接：配对鉴权、事件补发与文件存取")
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

    @Test("没有凭据或令牌无效时拒绝；配对码换到令牌后可凭令牌重连，配对码只能用一次")
    func pairingIssuesToken() async throws {
        let (server, bot, endpoint, cleanup) = try makeServer()
        defer { cleanup() }

        var rejected: String?
        let anonymous = EngineClient(endpoint: endpoint, kind: .app)
        anonymous.onRejected = { rejected = $0 }
        anonymous.start()
        #expect(await !anonymous.waitUntilReady(timeout: .seconds(3)))
        #expect(rejected != nil)

        let code = try ServerAuth(store: server.engine.store).createPairingCode()
        var issued: String?
        var snapshotBots: [String] = []
        let paired = EngineClient(endpoint: endpoint, kind: .app, credential: .pairing(code: code, deviceName: "测试 Mac"))
        paired.onTokenIssued = { issued = $0 }
        paired.onSnapshot = { snapshotBots = $0.bots.map(\.id) }
        paired.start()
        #expect(await paired.waitUntilReady(timeout: .seconds(3)))
        let token = try #require(issued)
        #expect(snapshotBots == [bot.id])
        #expect(ServerAuth(store: server.engine.store).tokens.map(\.name) == ["测试 Mac"])
        paired.stop()

        let reused = EngineClient(endpoint: endpoint, kind: .app, credential: .pairing(code: code, deviceName: "另一台"))
        reused.start()
        #expect(await !reused.waitUntilReady(timeout: .seconds(3)))

        let byToken = EngineClient(endpoint: endpoint, kind: .tool, credential: .token(token))
        byToken.start()
        #expect(await byToken.waitUntilReady(timeout: .seconds(3)))
    }

    @Test("重连时从上次的位置补发错过的事件，不再拉全量快照")
    func resumeReplaysMissedEvents() async throws {
        let (server, _, _, cleanup) = try makeServer()
        defer { cleanup() }
        var snapshots = 0
        var toasts: [String] = []
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onSnapshot = { _ in snapshots += 1 }
        app.onEvent = { if case .toast(let text) = $0 { toasts.append(text) } }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        server.engine.onEvent?(.toast("一"))
        try await waitUntil { toasts == ["一"] }

        // 断开期间广播的事件在重连后补发
        app.stop()
        try await waitUntil { !app.isReady }
        server.engine.onEvent?(.toast("二"))
        app.start()
        try await waitUntil { app.isReady && toasts.count == 2 }
        #expect(toasts == ["一", "二"])
        #expect(snapshots == 1)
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
        let issued = try await pairToken(server: server, endpoint: endpoint)
        let token = try #require(issued)
        let client = EngineClient(endpoint: endpoint, kind: .tool, credential: .token(token))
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

    private func pairToken(server: EngineServer, endpoint: EngineEndpoint) async throws -> String? {
        let code = try ServerAuth(store: server.engine.store).createPairingCode()
        var issued: String?
        let client = EngineClient(endpoint: endpoint, kind: .tool, credential: .pairing(code: code, deviceName: "test"))
        client.onTokenIssued = { issued = $0 }
        client.start()
        _ = await client.waitUntilReady(timeout: .seconds(3))
        client.stop()
        return issued
    }
}
