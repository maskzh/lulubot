import Foundation
import LuluBotCore
import NIOConcurrencyHelpers
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOWebSocket
#if canImport(Network)
import Network
import NIOTransportServices
#endif

/// server 地址：unix socket、WebSocket 或加密 WebSocket
public enum EngineEndpoint: Codable, Equatable, Sendable {
    case unix(path: String)
    case webSocket(host: String, port: Int)
    /// 加密 WebSocket（wss://），如 tailnet 节点的 `*.ts.net` 地址；仅 Apple 平台支持
    case secureWebSocket(host: String, port: Int)

    /// WebSocket 握手路径
    public static let webSocketPath = "/v1"
    /// 加密连接的默认端口
    public static let secureDefaultPort = 443
    /// 单帧上限
    package static let maxFrameSize = 64 << 20

    /// 是否远程连接
    public var isRemote: Bool {
        switch self {
        case .webSocket, .secureWebSocket: return true
        case .unix: return false
        }
    }

    /// 解析 `host:port`：`https://` / `wss://` 前缀或不带端口的 `*.ts.net` 域名走加密连接（默认 443），其余走明文（默认 defaultPort）
    public static func webSocket(parsing text: String, defaultPort: Int) -> EngineEndpoint? {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var scheme: String?
        if let range = rest.range(of: "://") {
            scheme = rest[..<range.lowerBound].lowercased()
            rest = String(rest[range.upperBound...])
        }
        if let slash = rest.firstIndex(of: "/") { rest = String(rest[..<slash]) }
        guard let (host, port) = hostAndPort(rest) else { return nil }
        if let port { guard (1...65535).contains(port) else { return nil } }
        let isSecure = scheme == "https" || scheme == "wss"
            || (scheme == nil && port == nil && host.lowercased().hasSuffix(TailnetDefaults.magicDNSSuffix))
        return isSecure
            ? .secureWebSocket(host: host, port: port ?? secureDefaultPort)
            : .webSocket(host: host, port: port ?? defaultPort)
    }

    /// 是否 tailnet 地址：MagicDNS 域名（`*.ts.net`）或 Tailscale 的 CGNAT 段 100.64.0.0/10
    public static func isTailnetHost(_ host: String) -> Bool {
        if host.lowercased().hasSuffix(TailnetDefaults.magicDNSSuffix) { return true }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    /// 拆出主机与显式端口（IPv6 写作 `[addr]:port`）；端口写了但不是数字时返回 nil
    private static func hostAndPort(_ text: String) -> (String, Int?)? {
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            let host = String(text[text.index(after: text.startIndex)..<close])
            let portText = text[text.index(after: close)...].drop { $0 == ":" }
            if portText.isEmpty { return (host, nil) }
            guard let port = Int(portText) else { return nil }
            return (host, port)
        }
        let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
        guard let host = parts.first, !host.isEmpty else { return nil }
        guard parts.count > 1 else { return (host, nil) }
        guard let port = Int(parts[1]) else { return nil }
        return (host, port)
    }
}

/// 一条帧连接，回调在主线程
@MainActor
public final class FrameConnection {
    private let channel: Channel
    /// 是否 WebSocket 连接
    public nonisolated let isRemote: Bool
    /// 对端地址（日志用）
    public nonisolated let peer: String
    private var onFrame: ((InboundServerFrame) -> Void)?
    private var onClose: (() -> Void)?
    /// `start` 之前到达的已解码入站帧
    private var buffered: [InboundServerFrame] = []
    private var isClosed = false
    private var hasStarted = false

    package nonisolated init(channel: Channel, isRemote: Bool) {
        self.channel = channel
        self.isRemote = isRemote
        self.peer = channel.remoteAddress.map { "\($0.ipAddress ?? "?"):\($0.port ?? 0)" } ?? "?"
    }

    /// 开始接收
    public func start(onFrame: @escaping (InboundServerFrame) -> Void, onClose: @escaping () -> Void) {
        self.onFrame = onFrame
        self.onClose = onClose
        hasStarted = true
        let pending = buffered
        buffered.removeAll()
        for inbound in pending { onFrame(inbound) }
        if isClosed {
            self.onClose = nil
            onClose()
        }
    }

    public func send<T: Encodable>(_ value: T) {
        guard let data = try? EngineProtocol.encode(value) else { return }
        send(encoded: data)
    }

    /// 发送已编码的帧
    package func send(encoded data: Data) {
        guard !isClosed else { return }
        channel.writeAndFlush(ByteBuffer(data: data), promise: nil)
    }

    public func close() {
        channel.close(promise: nil)
        channelClosed()
    }

    func deliver(_ inbound: InboundServerFrame) {
        guard !isClosed else { return }
        if let onFrame { onFrame(inbound) } else { buffered.append(inbound) }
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
        case secureUnsupported
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .upgradeRejected: return L("无法连接到该服务端", "Could not connect to this server")
            case .secureUnsupported: return L("当前平台不支持加密连接（wss://）", "Secure connections (wss://) are not supported on this platform")
            case .timedOut: return L("连接超时", "Connection timed out")
            }
        }
    }

    /// 单次建连与 WebSocket 升级的超时上限，防止半开连接僵死永不退出
    public nonisolated static let connectTimeout: Duration = .seconds(10)

    /// 远程地址改道：返回本机回环转发口的端口时改为明文连它（如 iOS 内置 tailnet，TLS 由转发口完成），返回 nil 时直连。
    /// 参数为原地址的主机、端口与是否加密；App 启动时设置一次
    public nonisolated(unsafe) static var tunnel: ((_ host: String, _ port: Int, _ secure: Bool) -> Int?)?

    /// 连接 server
    public nonisolated static func connect(
        to endpoint: EngineEndpoint,
        timeout: Duration = connectTimeout
    ) async throws -> FrameConnection {
        let group = MultiThreadedEventLoopGroup.singleton
        let nioTimeout = nioTimeAmount(timeout)
        switch endpoint {
        case .unix(let path):
            let channel = try await ClientBootstrap(group: group)
                .connectTimeout(nioTimeout)
                .channelInitializer { channel in channel.eventLoop.makeSucceededVoidFuture() }
                .connect(unixDomainSocketPath: path)
                .get()
            let connection = FrameConnection(channel: channel, isRemote: false)
            try await channel.pipeline.addHandlers(FrameHandlers.lineFramed(connection)).get()
            return connection
        case .webSocket(let host, let port), .secureWebSocket(let host, let port):
            let secure = if case .secureWebSocket = endpoint { true } else { false }
            guard let localPort = tunnel?(host, port, secure) else {
                return try await connectDirect(to: endpoint, timeout: timeout)
            }
            // 经本机转发口：明文连回环，Host 头保持原地址
            let promise = group.next().makePromise(of: FrameConnection.self)
            let bootstrap = ClientBootstrap(group: group)
                .connectTimeout(nioTimeout)
                .channelInitializer { channel in
                    upgradeToWebSocket(channel, host: host, port: port, promise: promise)
                }
            return try await finishUpgrade(promise, timeout: nioTimeout) {
                try await bootstrap.connect(host: "127.0.0.1", port: localPort).get()
            }
        }
    }

    /// 直连 WebSocket 地址
    private nonisolated static func connectDirect(
        to endpoint: EngineEndpoint,
        timeout: Duration
    ) async throws -> FrameConnection {
        let group = MultiThreadedEventLoopGroup.singleton
        let nioTimeout = nioTimeAmount(timeout)
        switch endpoint {
        case .unix:
            return try await connect(to: endpoint, timeout: timeout)
        case .webSocket(let host, let port):
            let promise = group.next().makePromise(of: FrameConnection.self)
            let bootstrap = ClientBootstrap(group: group)
                .connectTimeout(nioTimeout)
                .channelInitializer { channel in
                    upgradeToWebSocket(channel, host: host, port: port, promise: promise)
                }
            return try await finishUpgrade(promise, timeout: nioTimeout) {
                try await bootstrap.connect(host: host, port: port).get()
            }
        case .secureWebSocket(let host, let port):
            #if canImport(Network)
            let tlsGroup = NIOTSEventLoopGroup.singleton
            let promise = tlsGroup.next().makePromise(of: FrameConnection.self)
            // 证书按系统信任校验（tailnet 节点的 *.ts.net 证书由 Let's Encrypt 签发）
            let bootstrap = NIOTSConnectionBootstrap(group: tlsGroup)
                .connectTimeout(nioTimeout)
                .tlsOptions(NWProtocolTLS.Options())
                .channelInitializer { channel in
                    upgradeToWebSocket(channel, host: host, port: port, promise: promise)
                }
            return try await finishUpgrade(promise, timeout: nioTimeout) {
                try await bootstrap.connect(host: host, port: port).get()
            }
            #else
            throw ConnectError.secureUnsupported
            #endif
        }
    }

    /// 在 HTTP 连接上发起 WebSocket 升级，升级成功后换成帧管道并兑现 promise
    private nonisolated static func upgradeToWebSocket(
        _ channel: Channel, host: String, port: Int, promise: EventLoopPromise<FrameConnection>
    ) -> EventLoopFuture<Void> {
        let requester = WebSocketUpgradeRequester(host: host, port: port, promise: promise)
        let upgrader = NIOWebSocketClientUpgrader(
            requestKey: FrameHandlers.webSocketKey(),
            maxFrameSize: EngineEndpoint.maxFrameSize,
            upgradePipelineHandler: { channel, responseHead in
                let connection = FrameConnection(channel: channel, isRemote: true)
                let perMessageDeflate = WebSocketDeflate.isNegotiated(in: responseHead.headers)
                return channel.pipeline.addHandlers(
                    FrameHandlers.webSocketFramed(connection, isClient: true, perMessageDeflate: perMessageDeflate)
                ).map {
                    promise.succeed(connection)
                }
            }
        )
        // 升级完成，移除请求处理器
        let config: NIOHTTPClientUpgradeConfiguration = (upgraders: [upgrader], completionHandler: { _ in
            channel.pipeline.removeHandler(requester, promise: nil)
        })
        return channel.pipeline.addHTTPClientHandlers(withClientUpgrade: config).flatMap {
            channel.pipeline.addHandler(requester)
        }
    }

    /// 建连并等待升级结果（含整段升级超时保护，超时后自动关闭僵死 channel）
    private nonisolated static func finishUpgrade(
        _ promise: EventLoopPromise<FrameConnection>,
        timeout: TimeAmount,
        connect: () async throws -> Channel
    ) async throws -> FrameConnection {
        let channelBox = NIOLockedValueBox<Channel?>(nil)
        let scheduledTimeout = promise.futureResult.eventLoop.scheduleTask(in: timeout) {
            promise.fail(ConnectError.timedOut)
            channelBox.withLockedValue { $0 }?.close(promise: nil)
        }
        promise.futureResult.whenComplete { _ in
            scheduledTimeout.cancel()
        }
        let channel: Channel
        do {
            channel = try await connect()
        } catch {
            // 连不上（如 server 未启动）也要了结握手结果，否则 NIO 视为泄漏
            promise.fail(error)
            throw error
        }
        channelBox.withLockedValue { $0 = channel }
        promise.futureResult.whenFailure { _ in
            channel.close(promise: nil)
        }
        channel.closeFuture.whenComplete { _ in promise.fail(ConnectError.upgradeRejected) }
        return try await promise.futureResult.get()
    }

    /// 把 Swift `Duration` 转成 NIO `TimeAmount`（最小 1ns，防溢出）
    private nonisolated static func nioTimeAmount(_ duration: Duration) -> TimeAmount {
        let (seconds, attoseconds) = duration.components
        let nanos = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        if nanos.overflow { return .nanoseconds(Int64.max) }
        let subNanos = attoseconds / 1_000_000_000
        let total = nanos.partialValue.addingReportingOverflow(subNanos)
        return .nanoseconds(total.overflow ? Int64.max : max(1, total.partialValue))
    }
}

// MARK: - 管道

package enum FrameHandlers {
    /// unix socket：一行一个 JSON
    package static func lineFramed(_ connection: FrameConnection) -> [ChannelHandler] {
        [ByteToMessageHandler(LineFrameDecoder()), LineFrameEncoder(), FrameBridge(connection: connection)]
    }

    /// WebSocket 帧（在编解码器内完成分片重组以保留首片 `rsv1` 压缩标记）
    package static func webSocketFramed(
        _ connection: FrameConnection,
        isClient: Bool,
        perMessageDeflate: Bool = false
    ) -> [ChannelHandler] {
        [
            WebSocketFrameCodec(isClient: isClient, perMessageDeflate: perMessageDeflate),
            FrameBridge(connection: connection)
        ]
    }

    static func webSocketKey() -> String {
        Data((0..<16).map { _ in UInt8.random(in: .min ... .max) }).base64EncodedString()
    }
}

/// 在 NIO EventLoop 后台串行解码入站帧，再经主线程 FIFO 投递（帧与关闭严格保序）
final class FrameBridge: ChannelInboundHandler, Sendable {
    typealias InboundIn = ByteBuffer

    private let connection: FrameConnection
    private let decode: @Sendable (Data) -> InboundServerFrame?

    init(
        connection: FrameConnection,
        decode: @escaping @Sendable (Data) -> InboundServerFrame? = { try? EngineProtocol.decodeServerFrame(from: $0) }
    ) {
        self.connection = connection
        self.decode = decode
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = Data(buffer: unwrapInboundIn(data))
        guard let inbound = decode(bytes) else { return }
        let connection = connection
        DispatchQueue.main.async { MainActor.assumeIsolated { connection.deliver(inbound) } }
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

/// WebSocket 帧编解码（负责分片重组、控制帧回复与 RFC 7692 `permessage-deflate` 压/解压）
final class WebSocketFrameCodec: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = WebSocketFrame
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = WebSocketFrame

    private let isClient: Bool
    private let perMessageDeflate: Bool
    private var fragmentBuffer: ByteBuffer?
    private var fragmentCompressed = false

    init(isClient: Bool, perMessageDeflate: Bool = false) {
        self.isClient = isClient
        self.perMessageDeflate = perMessageDeflate
    }

    private var maskKey: WebSocketMaskingKey? { isClient ? .random() : nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        switch frame.opcode {
        case .ping:
            let pong = WebSocketFrame(fin: true, opcode: .pong, maskKey: maskKey, data: frame.unmaskedData)
            context.writeAndFlush(wrapOutboundOut(pong), promise: nil)
        case .pong:
            break
        case .connectionClose:
            fragmentBuffer = nil
            fragmentCompressed = false
            context.close(promise: nil)
        case .text, .binary:
            let payload = frame.unmaskedData
            guard payload.readableBytes <= EngineEndpoint.maxFrameSize else {
                context.close(promise: nil)
                return
            }
            if frame.fin {
                fragmentBuffer = nil
                fragmentCompressed = false
                deliverPayload(payload, compressed: frame.rsv1, context: context)
            } else {
                fragmentBuffer = payload
                fragmentCompressed = frame.rsv1
            }
        case .continuation:
            guard var buffer = fragmentBuffer else {
                context.close(promise: nil)
                return
            }
            var chunk = frame.unmaskedData
            guard buffer.readableBytes + chunk.readableBytes <= EngineEndpoint.maxFrameSize else {
                fragmentBuffer = nil
                fragmentCompressed = false
                context.close(promise: nil)
                return
            }
            buffer.writeBuffer(&chunk)
            if frame.fin {
                let compressed = fragmentCompressed
                fragmentBuffer = nil
                fragmentCompressed = false
                deliverPayload(buffer, compressed: compressed, context: context)
            } else {
                fragmentBuffer = buffer
            }
        default:
            break
        }
    }

    private func deliverPayload(_ payload: ByteBuffer, compressed: Bool, context: ChannelHandlerContext) {
        guard compressed else {
            context.fireChannelRead(wrapInboundOut(payload))
            return
        }
        guard perMessageDeflate else {
            context.close(promise: nil)
            return
        }
        do {
            let decoded = try WebSocketDeflate.decompress(
                Data(buffer: payload),
                maxOutputBytes: EngineEndpoint.maxFrameSize
            )
            context.fireChannelRead(wrapInboundOut(ByteBuffer(data: decoded)))
        } catch {
            context.close(promise: nil)
        }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        if perMessageDeflate,
           buffer.readableBytes >= WebSocketDeflate.compressionThreshold,
           let compressed = WebSocketDeflate.compress(Data(buffer: buffer)) {
            let frame = WebSocketFrame(
                fin: true,
                rsv1: true,
                opcode: .text,
                maskKey: maskKey,
                data: ByteBuffer(data: compressed)
            )
            context.write(wrapOutboundOut(frame), promise: promise)
            return
        }
        let frame = WebSocketFrame(fin: true, opcode: .text, maskKey: maskKey, data: buffer)
        context.write(wrapOutboundOut(frame), promise: promise)
    }
}

/// 发起 WebSocket 升级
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
        if WebSocketDeflate.isSupported {
            headers.add(name: "Sec-WebSocket-Extensions", value: WebSocketDeflate.extensionHeaderValue)
        }
        let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: EngineEndpoint.webSocketPath, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        // 读到普通应答即升级失败
        promise.fail(FrameConnection.ConnectError.upgradeRejected)
        context.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        promise.fail(error)
        context.close(promise: nil)
    }
}
