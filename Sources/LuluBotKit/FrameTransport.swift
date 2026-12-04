import Foundation
import LuluBotCore
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// lulubot-server 的连接地址：本机 unix socket，或远程 WebSocket（`ws://<host>:<port>/v1`）
public enum EngineEndpoint: Codable, Equatable, Sendable {
    case unix(path: String)
    case webSocket(host: String, port: Int)

    /// WebSocket 握手路径
    public static let webSocketPath = "/v1"
    /// 单帧 JSON 的上限（快照、附件分块都在其内）
    package static let maxFrameSize = 64 << 20

    /// 是否为远程连接（文件经 `readFile` / `uploadFile` 存取）
    public var isRemote: Bool {
        if case .webSocket = self { return true }
        return false
    }

    /// 解析 `ws://host:port`（端口缺省为 `defaultPort`）
    public static func webSocket(parsing text: String, defaultPort: Int) -> EngineEndpoint? {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = rest.range(of: "://") { rest = String(rest[range.upperBound...]) }
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        guard !rest.isEmpty else { return nil }
        if rest.hasPrefix("[") {
            // IPv6：[addr]:port
            guard let close = rest.firstIndex(of: "]") else { return nil }
            let host = String(rest[rest.index(after: rest.startIndex)..<close])
            let portText = rest[rest.index(after: close)...].drop { $0 == ":" }
            return .webSocket(host: host, port: Int(portText) ?? defaultPort)
        }
        let parts = rest.split(separator: ":", maxSplits: 1).map(String.init)
        guard let host = parts.first, !host.isEmpty else { return nil }
        let port = parts.count > 1 ? Int(parts[1]) : defaultPort
        guard let port, (1...65535).contains(port) else { return nil }
        return .webSocket(host: host, port: port)
    }
}

/// 一条与对端的连接：一帧一个 JSON（unix socket 上按行分隔，WebSocket 上一帧一条）。
/// 收帧与断开回调都在主线程上，按到达顺序投递
@MainActor
public final class FrameConnection {
    private let channel: Channel
    /// 是否经 WebSocket 远程连入 / 连出
    public nonisolated let isRemote: Bool
    private var onFrame: ((Data) -> Void)?
    private var onClose: (() -> Void)?
    /// `start` 之前到达的帧
    private var buffered: [Data] = []
    private var isClosed = false
    private var hasStarted = false

    package nonisolated init(channel: Channel, isRemote: Bool) {
        self.channel = channel
        self.isRemote = isRemote
    }

    /// 开始接收：之前到达的帧立即补发；已断开时立即回调 `onClose`
    public func start(onFrame: @escaping (Data) -> Void, onClose: @escaping () -> Void) {
        self.onFrame = onFrame
        self.onClose = onClose
        hasStarted = true
        let pending = buffered
        buffered.removeAll()
        for data in pending { onFrame(data) }
        if isClosed {
            self.onClose = nil
            onClose()
        }
    }

    public func send<T: Encodable>(_ value: T) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        send(encoded: data)
    }

    /// 发送已编码好的一帧（广播时只编码一次）
    package func send(encoded data: Data) {
        guard !isClosed else { return }
        channel.writeAndFlush(ByteBuffer(data: data), promise: nil)
    }

    public func close() {
        channel.close(promise: nil)
        channelClosed()
    }

    func deliver(_ data: Data) {
        guard !isClosed else { return }
        if let onFrame { onFrame(data) } else { buffered.append(data) }
    }

    func channelClosed() {
        guard !isClosed else { return }
        isClosed = true
        guard hasStarted else { return }
        let callback = onClose
        onClose = nil
        onFrame = nil
        callback?()
    }

    // MARK: - 建立连接

    public enum ConnectError: LocalizedError {
        case upgradeRejected

        public var errorDescription: String? {
            switch self {
            case .upgradeRejected: return L("对方不是 lulubot-server 或拒绝了连接", "The peer is not a lulubot-server or refused the connection")
            }
        }
    }

    /// 连接到 server（unix socket 或 WebSocket），握手完成后返回
    public nonisolated static func connect(to endpoint: EngineEndpoint) async throws -> FrameConnection {
        let group = MultiThreadedEventLoopGroup.singleton
        switch endpoint {
        case .unix(let path):
            let channel = try await ClientBootstrap(group: group)
                .channelInitializer { channel in channel.eventLoop.makeSucceededVoidFuture() }
                .connect(unixDomainSocketPath: path)
                .get()
            let connection = FrameConnection(channel: channel, isRemote: false)
            try await channel.pipeline.addHandlers(FrameHandlers.lineFramed(connection)).get()
            return connection
        case .webSocket(let host, let port):
            let promise = group.next().makePromise(of: FrameConnection.self)
            let bootstrap = ClientBootstrap(group: group).channelInitializer { channel in
                let requester = WebSocketUpgradeRequester(host: host, port: port, promise: promise)
                let upgrader = NIOWebSocketClientUpgrader(
                    requestKey: FrameHandlers.webSocketKey(),
                    maxFrameSize: EngineEndpoint.maxFrameSize,
                    upgradePipelineHandler: { channel, _ in
                        let connection = FrameConnection(channel: channel, isRemote: true)
                        return channel.pipeline.addHandlers(FrameHandlers.webSocketFramed(connection, isClient: true)).map {
                            promise.succeed(connection)
                        }
                    }
                )
                // 升级完成后移除发请求的处理器，之后的入站数据都是 WebSocket 帧
                let config: NIOHTTPClientUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { _ in
                    channel.pipeline.removeHandler(requester, promise: nil)
                })
                return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: config).flatMap {
                    channel.pipeline.addHandler(requester)
                }
            }
            let channel = try await bootstrap.connect(host: host, port: port).get()
            channel.closeFuture.whenComplete { _ in promise.fail(ConnectError.upgradeRejected) }
            return try await promise.futureResult.get()
        }
    }
}

// MARK: - 管道

package enum FrameHandlers {
    /// unix socket：一行一个 JSON
    package static func lineFramed(_ connection: FrameConnection) -> [ChannelHandler] {
        [ByteToMessageHandler(LineFrameDecoder()), LineFrameEncoder(), FrameBridge(connection: connection)]
    }

    /// WebSocket：一帧一个 JSON（客户端发出的帧需加掩码）
    package static func webSocketFramed(_ connection: FrameConnection, isClient: Bool) -> [ChannelHandler] {
        [
            NIOWebSocketFrameAggregator(
                minNonFinalFragmentSize: 0,
                maxAccumulatedFrameCount: Int.max,
                maxAccumulatedFrameSize: EngineEndpoint.maxFrameSize
            ),
            WebSocketFrameCodec(isClient: isClient),
            FrameBridge(connection: connection)
        ]
    }

    static func webSocketKey() -> String {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    }
}

/// 把收到的帧与断开事件按顺序转到主线程
final class FrameBridge: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let connection: FrameConnection

    init(connection: FrameConnection) {
        self.connection = connection
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = Data(buffer: unwrapInboundIn(data))
        let connection = connection
        DispatchQueue.main.async { MainActor.assumeIsolated { connection.deliver(data) } }
    }

    func channelInactive(context: ChannelHandlerContext) {
        let connection = connection
        DispatchQueue.main.async { MainActor.assumeIsolated { connection.channelClosed() } }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// 按换行切帧
struct LineFrameDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer

    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        guard let newline = buffer.readableBytesView.firstIndex(of: 0x0A) else { return .needMoreData }
        let length = newline - buffer.readerIndex
        if let line = buffer.readSlice(length: length), line.readableBytes > 0 {
            context.fireChannelRead(wrapInboundOut(line))
        }
        buffer.moveReaderIndex(forwardBy: 1)
        return .continue
    }
}

/// 每帧末尾补换行
final class LineFrameEncoder: ChannelOutboundHandler, Sendable {
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        var buffer = unwrapOutboundIn(data)
        buffer.writeInteger(UInt8(0x0A))
        context.write(wrapOutboundOut(buffer), promise: promise)
    }
}

/// WebSocket 帧与 JSON 帧互转；回应 ping，收到关闭帧即断开
final class WebSocketFrameCodec: ChannelDuplexHandler, Sendable {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = WebSocketFrame

    private let isClient: Bool

    init(isClient: Bool) {
        self.isClient = isClient
    }

    private var maskKey: WebSocketMaskingKey? { isClient ? .random() : nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .text, .binary:
            context.fireChannelRead(wrapInboundOut(frame.unmaskedData))
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: maskKey, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: maskKey, data: unwrapOutboundIn(data))
        context.write(wrapOutboundOut(frame), promise: promise)
    }
}

/// 连上后发出 WebSocket 升级请求；对方不升级（普通 HTTP 应答）时判定失败
final class WebSocketUpgradeRequester: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPClientResponsePart
    typealias OutboundOut = HTTPClientRequestPart

    private let host: String
    private let port: Int
    private let promise: EventLoopPromise<FrameConnection>

    init(host: String, port: Int, promise: EventLoopPromise<FrameConnection>) {
        self.host = host
        self.port = port
        self.promise = promise
    }

    func channelActive(context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Host", value: "\(host):\(port)")
        headers.add(name: "Content-Length", value: "0")
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: EngineEndpoint.webSocketPath, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // 升级成功时本处理器会被移除，能读到普通应答说明对方拒绝了升级
        promise.fail(FrameConnection.ConnectError.upgradeRejected)
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}
