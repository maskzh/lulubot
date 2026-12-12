import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("远程连接：WebSocket 握手、事件补发与文件存取")
struct RemoteConnectionTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 带一个 Bot、同时监听 WebSocket 的临时 server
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
        app.onEvent = { if case .toast(let text, _) = $0 { toasts.append(text) } }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        #expect(snapshotBots == [bot.id])
        server.engine.onEvent?(.toast("远程"))
        try await waitUntil { toasts == ["远程"] }
        #expect(toasts == ["远程"])
    }

    @Test("立即重连（回到前台）：按事件位置补发不重拉快照，也不对外报断开，之后照常收事件")
    func reconnectResumesWithoutSnapshotOrDisconnect() async throws {
        let (server, _, endpoint, cleanup) = try makeServer()
        defer { cleanup() }
        var snapshots = 0
        var changes: [Bool] = []
        var toasts: [String] = []
        let app = EngineClient(endpoint: endpoint, kind: .app)
        app.onSnapshot = { _ in snapshots += 1 }
        app.onConnectionChange = { changes.append($0) }
        app.onEvent = { if case .toast(let text, _) = $0 { toasts.append(text) } }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        app.reconnect()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        server.engine.onEvent?(.toast("重连后"))
        try await waitUntil { toasts == ["重连后"] }
        #expect(toasts == ["重连后"])
        #expect(snapshots == 1)
        #expect(changes == [true, true])
    }

    @Test("进后台安静断开、回前台立即重连：不对外报断开，按事件位置补发")
    func pauseAndReconnectStayQuiet() async throws {
        let (server, _, endpoint, cleanup) = try makeServer()
        defer { cleanup() }
        var snapshots = 0
        var changes: [Bool] = []
        var toasts: [String] = []
        let app = EngineClient(endpoint: endpoint, kind: .app)
        app.onSnapshot = { _ in snapshots += 1 }
        app.onConnectionChange = { changes.append($0) }
        app.onEvent = { if case .toast(let text, _) = $0 { toasts.append(text) } }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        app.pause()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!app.isReady)
        app.reconnect()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        server.engine.onEvent?(.toast("回前台"))
        try await waitUntil { toasts == ["回前台"] }
        #expect(snapshots == 1)
        #expect(changes == [true, true])
    }

    @Test("回前台重连后短时间内连不上不报断开（网络刚恢复），超过宽限期仍连不上才报")
    func reconnectFailuresReportedAfterGrace() async throws {
        var changes: [Bool] = []
        // 没有任何服务监听的地址，连接立即被拒
        let app = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .app)
        app.onConnectionChange = { changes.append($0) }
        app.start()
        app.pause()
        app.reconnect()
        try await Task.sleep(for: .milliseconds(800))
        #expect(!changes.contains(false))
        try await Task.sleep(for: EngineClient.quietReconnectGrace + .seconds(2))
        #expect(changes.last == false)
        app.stop()
    }

    @Test("回前台重连时已连上、握手补发超过宽限期仍在进行：不报断开（避免连上前闪一下感叹号）")
    func slowHandshakePastGraceStaysConnecting() async throws {
        // 只接受连接、不回握手：模拟 tailnet 上握手与补发较慢
        let listener = try EngineListener.bindWebSocket(host: "127.0.0.1", port: 0) { connection in
            connection.start(onFrame: { _ in }, onClose: {})
        }
        defer { listener.close(promise: nil) }
        let port = try #require(listener.localAddress?.port)
        var changes: [Bool] = []
        let app = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: port), kind: .app)
        app.reconnectGrace = .milliseconds(300)
        app.onConnectionChange = { changes.append($0) }
        app.start()
        defer { app.stop() }
        app.pause()
        app.reconnect()
        try await Task.sleep(for: .milliseconds(900))
        #expect(!changes.contains(false), "连接已建立、握手进行中不应报断开：\(changes)")
    }

    @Test("旧版 server 读不懂握手直接断开：远程客户端停止重连并给出原因")
    func handshakeDroppedByOldServerIsReported() async throws {
        // 模拟旧版 server：收到任何帧（握手）都直接断开
        let listener = try EngineListener.bindWebSocket(host: "127.0.0.1", port: 0) { connection in
            connection.start(onFrame: { _ in connection.close() }, onClose: {})
        }
        defer { listener.close(promise: nil) }
        let port = try #require(listener.localAddress?.port)
        var rejection: String?
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: port), kind: .mobile)
        client.onRejected = { rejection = $0 }
        client.start()
        defer { client.stop() }
        for _ in 0..<250 where rejection == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(rejection != nil)
    }

    @Test("设置了 tunnel 时 tailnet 地址改走它给的本机转发口（加密地址也明文连转发口），其余地址直连")
    func tunnelRedirectsTailnetHosts() async throws {
        let (_, _, endpoint, cleanup) = try makeServer()
        defer { cleanup() }
        guard case .webSocket(_, let serverPort) = endpoint else { return }
        var asked: [String] = []
        FrameConnection.tunnel = { host, port, secure in
            guard host == "lulubot.tunnel-test.ts.net" else { return nil }
            asked.append("\(host):\(port):\(secure)")
            return serverPort
        }
        defer { FrameConnection.tunnel = nil }
        let connection = try await FrameConnection.connect(to: .secureWebSocket(host: "lulubot.tunnel-test.ts.net", port: 443))
        connection.close()
        #expect(asked == ["lulubot.tunnel-test.ts.net:443:true"])
    }

    @Test("探测后台服务：只留下能完成握手的地址，保持原顺序；连不上的不拖住结果")
    func probesReachableServers() async throws {
        let (_, _, live, cleanup) = try makeServer()
        defer { cleanup() }
        let listener = try EngineListener.bindWebSocket(host: "127.0.0.1", port: 0) { _ in }
        let closedPort = try #require(listener.localAddress?.port)
        try await listener.close().get()
        let dead = EngineEndpoint.webSocket(host: "127.0.0.1", port: closedPort)
        let reachable = await ServerProbe.reachable([dead, live], timeout: .seconds(3))
        #expect(reachable == [live])
    }

    @Test("server 没在监听时连接直接报错，不留下未完成的握手结果")
    func connectRefusedFailsCleanly() async throws {
        // 先占一个空闲端口再关掉，确保没人监听
        let listener = try EngineListener.bindWebSocket(host: "127.0.0.1", port: 0) { _ in }
        let port = try #require(listener.localAddress?.port)
        try await listener.close().get()
        await #expect(throws: (any Error).self) {
            _ = try await FrameConnection.connect(to: .webSocket(host: "127.0.0.1", port: port))
        }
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

    @Test("按小块读文件时逐块回报下载进度，最后到 1")
    func readFileReportsProgress() async throws {
        // 持有 server，丢掉会立刻释放、请求永远等不到应答
        let (server, _, endpoint, cleanup) = try makeServer()
        defer {
            _ = server
            cleanup()
        }
        let client = EngineClient(endpoint: endpoint, kind: .tool)
        client.start()
        #expect(await client.waitUntilReady(timeout: .seconds(3)))

        let local = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-progress-\(UUID().uuidString).bin")
        let content = Data((0..<10_000).map { UInt8(truncatingIfNeeded: $0) })
        try content.write(to: local)
        defer { try? FileManager.default.removeItem(at: local) }

        var reported: [Double] = []
        let data = try await client.readFile(path: local.path, chunkSize: 4000) { reported.append($0) }
        #expect(data == content)
        #expect(reported == [0.4, 0.8, 1.0])
    }

    @Test("远程查询 server 上的文件是否存在：在的为 true，已删的为 false")
    func remoteFileExists() async throws {
        let (server, _, endpoint, cleanup) = try makeServer()
        defer {
            _ = server
            cleanup()
        }
        let client = EngineClient(endpoint: endpoint, kind: .tool)
        client.start()
        #expect(await client.waitUntilReady(timeout: .seconds(3)))

        let local = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-exists-\(UUID().uuidString).pdf")
        try Data("x".utf8).write(to: local)
        #expect(await client.fileExists(path: local.path) == true)
        try FileManager.default.removeItem(at: local)
        #expect(await client.fileExists(path: local.path) == false)
    }

    @Test("tailnet 地址：ts.net 域名与 100.64.0.0/10 的 IPv4，其余不是")
    func recognizesTailnetHosts() {
        #expect(EngineEndpoint.isTailnetHost("lulubot.tail4911d8.ts.net"))
        #expect(EngineEndpoint.isTailnetHost("LULUBOT.TAIL1.TS.NET"))
        #expect(EngineEndpoint.isTailnetHost("100.96.107.116"))
        #expect(EngineEndpoint.isTailnetHost("100.127.0.1"))
        #expect(!EngineEndpoint.isTailnetHost("100.128.0.1"))
        #expect(!EngineEndpoint.isTailnetHost("100.63.0.1"))
        #expect(!EngineEndpoint.isTailnetHost("192.168.1.10"))
        #expect(!EngineEndpoint.isTailnetHost("example.com"))
    }

    @Test("地址解析：IP:端口走明文；https / wss 前缀或不带端口的 ts.net 域名走加密，默认 443")
    func parsesSecureAddresses() {
        let port = EngineProtocol.defaultPort
        #expect(EngineEndpoint.webSocket(parsing: "100.119.10.97:7788", defaultPort: port) == .webSocket(host: "100.119.10.97", port: 7788))
        #expect(EngineEndpoint.webSocket(parsing: "100.119.10.97", defaultPort: port) == .webSocket(host: "100.119.10.97", port: port))
        #expect(EngineEndpoint.webSocket(parsing: "lulubot.tail1.ts.net", defaultPort: port) == .secureWebSocket(host: "lulubot.tail1.ts.net", port: 443))
        #expect(EngineEndpoint.webSocket(parsing: "lulubot.tail1.ts.net:7788", defaultPort: port) == .webSocket(host: "lulubot.tail1.ts.net", port: 7788))
        #expect(EngineEndpoint.webSocket(parsing: "https://lulubot.example.com", defaultPort: port) == .secureWebSocket(host: "lulubot.example.com", port: 443))
        #expect(EngineEndpoint.webSocket(parsing: "wss://lulubot.example.com:8443/v1", defaultPort: port) == .secureWebSocket(host: "lulubot.example.com", port: 8443))
        #expect(EngineEndpoint.webSocket(parsing: "ws://mac.local", defaultPort: port) == .webSocket(host: "mac.local", port: port))
        #expect(EngineEndpoint.secureWebSocket(host: "a.ts.net", port: 443).isRemote)
    }

    @Test("建连/WebSocket 升级超时：对端只接受 TCP 不应答时按超时失败并关闭连接，不永挂")
    func connectTimesOutWhenPeerNeverRepliesToUpgrade() async throws {
        let group = MultiThreadedEventLoopGroup.singleton
        // 黑洞监听：接收 TCP 后不写任何 HTTP 响应
        let listener = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .bind(host: "127.0.0.1", port: 0)
            .get()
        defer { listener.close(promise: nil) }
        let port = try #require(listener.localAddress?.port)

        let started = ContinuousClock.now
        do {
            _ = try await FrameConnection.connect(
                to: .webSocket(host: "127.0.0.1", port: port),
                timeout: .milliseconds(200)
            )
            Issue.record("期望超时失败，实际却建连成功")
        } catch let error as FrameConnection.ConnectError {
            guard case .timedOut = error else {
                Issue.record("期望 ConnectError.timedOut，实际：\(error)")
                return
            }
        }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test("静默重连宽限期为 5 秒")
    func quietReconnectGraceIsFiveSeconds() {
        #expect(EngineClient.quietReconnectGrace == .seconds(5))
    }
}
