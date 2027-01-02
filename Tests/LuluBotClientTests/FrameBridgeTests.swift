import Foundation
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOConcurrencyHelpers
import Testing
import LuluBotCore
@testable import LuluBotKit

/// 真实 NIO 单线程 EventLoop 上的本地 unix socket 连接对，避免跨线程误用 EmbeddedChannel
private final class LocalSocketPair: @unchecked Sendable {
    let group: MultiThreadedEventLoopGroup
    let listener: Channel
    let client: Channel
    let server: Channel
    let path: String

    private init(group: MultiThreadedEventLoopGroup, listener: Channel, client: Channel, server: Channel, path: String) {
        self.group = group
        self.listener = listener
        self.client = client
        self.server = server
        self.path = path
    }

    static func make() async throws -> LocalSocketPair {
        let path = "/tmp/lb-fb-\(UUID().uuidString.prefix(8)).sock"
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let accepted = group.next().makePromise(of: Channel.self)
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                accepted.succeed(channel)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
            .bind(unixDomainSocketPath: path)
            .get()
        let client = try await ClientBootstrap(group: group)
            .channelInitializer { $0.eventLoop.makeSucceededVoidFuture() }
            .connect(unixDomainSocketPath: path)
            .get()
        let server = try await accepted.futureResult.get()
        return LocalSocketPair(group: group, listener: listener, client: client, server: server, path: path)
    }

    /// 从服务端写入原始字节（可紧跟关闭连接），由 NIO 在服务端 EventLoop 上串行执行
    func sendFromServer(_ data: Data, thenClose: Bool = false) async throws {
        try await server.writeAndFlush(ByteBuffer(data: data)).get()
        if thenClose { try? await server.close().get() }
    }

    func close() async {
        try? await client.close().get()
        try? await server.close().get()
        try? await listener.close().get()
        try? await group.shutdownGracefully()
        try? FileManager.default.removeItem(atPath: path)
    }
}

@MainActor
@Suite("FrameBridge 后台解码、主线程保序派发与连接代次守卫")
struct FrameBridgeTests {
    private func makeConnection(_ channel: EmbeddedChannel = EmbeddedChannel()) -> FrameConnection {
        FrameConnection(channel: channel, isRemote: false)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(timeout: Duration = .seconds(30), _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    @Test("解码在 EventLoop 后台线程执行，帧先于紧随的关闭回调交付主线程")
    func decodesOffMainAndPreservesFrameBeforeClose() async throws {
        let pair = try await LocalSocketPair.make()
        defer { Task { await pair.close() } }
        let connection = FrameConnection(channel: pair.client, isRemote: false)
        let decodedOnMain = NIOLockedValueBox<Bool?>(nil)
        let deliveredOnMain = NIOLockedValueBox<Bool?>(nil)
        let bridge = FrameBridge(connection: connection) { data in
            decodedOnMain.withLockedValue { $0 = Thread.isMainThread }
            return try? EngineProtocol.decodeServerFrame(from: data)
        }
        let handlers: [ChannelHandler] = [ByteToMessageHandler(LineFrameDecoder()), bridge]
        try await pair.client.pipeline.addHandlers(handlers).get()

        var events: [String] = []
        connection.start(
            onFrame: { inbound in
                deliveredOnMain.withLockedValue { $0 = Thread.isMainThread }
                if case .unknownEvent(let name, let seq) = inbound {
                    events.append("frame:\(name):\(seq ?? -1)")
                } else {
                    events.append("frame:other")
                }
            },
            onClose: { events.append("close") }
        )

        let frame = Data((#"{"event":"futureTelemetry","seq":7,"data":{}}"# + "\n").utf8)
        try await pair.sendFromServer(frame, thenClose: true)
        #expect(await waitUntil { events.count == 2 })
        await drainMainQueue()

        #expect(decodedOnMain.withLockedValue { $0 } == false)
        #expect(deliveredOnMain.withLockedValue { $0 } == true)
        #expect(events == ["frame:futureTelemetry:7", "close"])
    }

    @Test("未知事件经 FrameBridge 解码交付 EngineClient 后仍推进游标")
    func unknownEventAdvancesCursorThroughBridge() async throws {
        let pair = try await LocalSocketPair.make()
        defer { Task { await pair.close() } }
        let connection = FrameConnection(channel: pair.client, isRemote: false)
        let bridge = FrameBridge(connection: connection)
        let handlers: [ChannelHandler] = [ByteToMessageHandler(LineFrameDecoder()), bridge]
        try await pair.client.pipeline.addHandlers(handlers).get()

        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-unknown-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        defer { client.stop() }
        client.resume(from: EventCursor(epoch: "ep-1", seq: 40))
        client.connection = connection
        client.generation = 1
        connection.start(
            onFrame: { inbound in client.receive(inbound, from: connection, generation: 1) },
            onClose: {}
        )

        let frame = Data((#"{"event":"futureTelemetry","seq":99,"data":{"x":1}}"# + "\n").utf8)
        try await pair.sendFromServer(frame)
        #expect(await waitUntil { client.eventCursor == EventCursor(epoch: "ep-1", seq: 99) })
    }

    @Test("连接替换或代次变更后，旧连接延迟到达的帧与关闭被丢弃")
    func staleConnectionFramesAndCloseDropped() async {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-stale-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        defer { client.stop() }
        let oldConnection = makeConnection()
        let newConnection = makeConnection()
        var receivedEvents = 0
        var connectionChanges: [Bool] = []
        client.onEvent = { _ in receivedEvents += 1 }
        client.onConnectionChange = { connectionChanges.append($0) }
        client.resume(from: EventCursor(epoch: "ep-1", seq: 1))

        client.connection = oldConnection
        client.generation = 1
        let frame = InboundServerFrame.frame(.event(.speechRecognitionAvailable(true), seq: 2))
        client.receive(frame, from: oldConnection, generation: 1)
        #expect(receivedEvents == 1)
        #expect(client.eventCursor == EventCursor(epoch: "ep-1", seq: 2))

        // 连接被替换：旧连接迟到帧丢弃
        client.connection = newConnection
        client.generation = 2
        client.receive(frame, from: oldConnection, generation: 2)
        #expect(receivedEvents == 1)

        // 同一连接但代次已推进：迟到帧丢弃
        client.connection = oldConnection
        client.generation = 2
        client.receive(frame, from: oldConnection, generation: 1)
        #expect(receivedEvents == 1)

        // 旧连接关闭回调不得覆盖新连接
        client.connection = newConnection
        client.generation = 2
        client.connectionClosed(from: oldConnection, generation: 2)
        client.connectionClosed(from: oldConnection, generation: 1)
        #expect(client.connection === newConnection)
        #expect(connectionChanges.isEmpty)

        // 停止后任何帧与关闭都丢弃
        client.stop()
        client.connection = newConnection
        client.generation = 10
        client.receive(frame, from: newConnection, generation: 10)
        client.connectionClosed(from: newConnection, generation: 10)
        #expect(receivedEvents == 1)
        #expect(connectionChanges.isEmpty)
    }

    @Test("pause / stop / reconnect 均推进代次并断开旧连接")
    func lifecycleAdvancesGenerationAndClosesOldConnection() async {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-lifecycle-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        defer { client.stop() }

        let pauseChannel = EmbeddedChannel()
        let pauseConnection = makeConnection(pauseChannel)
        client.connection = pauseConnection
        client.generation = 0
        client.pause()
        #expect(client.generation > 0)
        #expect(client.connection == nil)
        #expect(!pauseChannel.isActive)

        let reconnectChannel = EmbeddedChannel()
        let reconnectConnection = makeConnection(reconnectChannel)
        client.connection = reconnectConnection
        let beforeReconnect = client.generation
        client.reconnect()
        #expect(client.generation > beforeReconnect)
        #expect(client.connection == nil)
        #expect(!reconnectChannel.isActive)

        let stopChannel = EmbeddedChannel()
        let stopConnection = makeConnection(stopChannel)
        client.connection = stopConnection
        let beforeStop = client.generation
        client.stop()
        #expect(client.generation > beforeStop)
        #expect(client.connection == nil)
        #expect(!stopChannel.isActive)
    }

    @Test("resume 应答后立刻断线不会把已断连接标记为 ready")
    func resumeOkThenCloseKeepsNotReady() async {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-resume-close-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .app
        )
        defer { client.stop() }
        let connection = makeConnection()
        client.connection = connection
        client.generation = 2
        client.resume(from: EventCursor(epoch: "ep-1", seq: 10))
        var changes: [Bool] = []
        client.onConnectionChange = { changes.append($0) }

        client.handle(.reply(id: 0, .hello(protocolVersion: EngineProtocol.version, build: "test")))
        for _ in 0..<3 { await Task.yield() }
        // 模拟 resume.ok 与紧随的 channelInactive 同批投递
        client.receive(.frame(.reply(id: 1, .ok)), from: connection, generation: 2)
        client.connectionClosed(from: connection, generation: 2)
        for _ in 0..<5 { await Task.yield() }

        #expect(!client.isReady)
        #expect(!changes.contains(true))
        #expect(client.connection == nil)
    }

    @Test("snapshot 应答后立刻断线不会把已断连接标记为 ready")
    func snapshotThenCloseKeepsNotReady() async {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-snapshot-close-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        defer { client.stop() }
        let connection = makeConnection()
        client.connection = connection
        client.generation = 3
        var changes: [Bool] = []
        var snapshots = 0
        client.onConnectionChange = { changes.append($0) }
        client.onSnapshot = { _ in snapshots += 1 }

        client.handle(.reply(id: 0, .hello(protocolVersion: EngineProtocol.version, build: "test")))
        for _ in 0..<3 { await Task.yield() }
        let snapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            installedAgentIds: [], readCursors: [:], isRexInstalled: true,
            botModels: [:], botUsages: [:], homeDirectory: "/tmp",
            speechRecognitionAvailable: false
        )
        client.receive(.frame(.reply(id: 1, .snapshot(snapshot, cursor: EventCursor(epoch: "ep", seq: 1)))), from: connection, generation: 3)
        client.connectionClosed(from: connection, generation: 3)
        for _ in 0..<5 { await Task.yield() }

        #expect(snapshots == 1)
        #expect(!client.isReady)
        #expect(!changes.contains(true))
        #expect(client.connection == nil)
    }

    @Test("从没连上过的连接主动重连：宽限期内拨号失败不报断开")
    func neverConnectedReconnectFailureStaysQuietInGrace() async {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-quiet-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        defer { client.stop() }
        var changes: [Bool] = []
        client.onConnectionChange = { changes.append($0) }
        client.reconnectGrace = .seconds(30)

        client.reconnect()
        try? await Task.sleep(for: .milliseconds(300))

        #expect(changes.isEmpty)
    }

    @Test("宽限期届满时拨号仍在进行：不报断开，等这次拨号结果")
    func graceExpiryWhileDialingDoesNotReportDisconnected() async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        // 只接受连接、不应答 WebSocket 升级，拨号会一直挂到超时
        let listener = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = try #require(listener.localAddress?.port)
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: port), serverURL: nil, kind: .mobile)
        defer { client.stop() }
        var changes: [Bool] = []
        client.onConnectionChange = { changes.append($0) }
        client.reconnectGrace = .milliseconds(100)

        // 先暂停（模拟退后台），回前台重连才有宽限期
        client.pause()
        client.reconnect()
        try? await Task.sleep(for: .milliseconds(500))

        #expect(changes.isEmpty)
        client.stop()
        try? await listener.close().get()
        try? await group.shutdownGracefully()
    }

    @Test("RFC3339 日期编解码与 decodeServerFrame 可并发在后台线程调用")
    func concurrentDateCodecAndDecode() async {
        let frameData = Data(#"{"event":"futureTelemetry","seq":5,"data":{}}"#.utf8)
        let results = await withTaskGroup(of: Bool.self) { group in
            for i in 0..<100 {
                group.addTask {
                    let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(i) / 1000)
                    let encoded = RFC3339DateCodec.format(date)
                    guard let parsed = RFC3339DateCodec.parse(encoded) else { return false }
                    guard let inbound = try? EngineProtocol.decodeServerFrame(from: frameData) else { return false }
                    guard case .unknownEvent(_, let seq) = inbound, seq == 5 else { return false }
                    return abs(parsed.timeIntervalSince(date)) < 0.001
                }
            }
            var allOK = true
            for await ok in group where !ok { allOK = false }
            return allOK
        }
        #expect(results)
    }
}
