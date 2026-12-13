import Foundation
import LuluBotCore
import NIOCore
import NIOHTTP1
import NIOPosix

/// lulubot MCP 的本机 Streamable HTTP 入口（`POST /mcp/<Bot id>`，无会话状态，server 重启后客户端照常续用）：
/// - 只绑 127.0.0.1，并校验令牌、拒绝浏览器发起的请求（带 Origin）；
/// - `tools/call` 可能等用户作答很久（render），用 SSE 回应并定时发保活注释，避免连接被空闲超时断开
final class MCPHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    /// 处理一条请求：Bot id + 会话标识（请求头，可能为空）+ JSON-RPC 请求体 → 响应体；Bot 不存在时为 nil
    typealias Handle = @MainActor @Sendable (String, String?, Data) async -> Data?

    /// 单个请求体的大小上限
    static let maxBodyBytes = 8 << 20
    /// SSE 保活注释的发送间隔
    static let keepAliveInterval: TimeAmount = .seconds(15)

    private let token: String
    private let handle: Handle
    private var head: HTTPRequestHead?
    private var body = ByteBuffer()
    private var keepAlive: RepeatedTask?

    init(token: String, handle: @escaping Handle) {
        self.token = token
        self.handle = handle
    }

    static func bind(port: Int, token: String, handle: @escaping Handle) throws -> Channel {
        try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline().flatMap {
                    channel.pipeline.addHandler(MCPHTTPHandler(token: token, handle: handle))
                }
            }
            .bind(host: "127.0.0.1", port: port)
            .wait()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let next):
            head = next
            body.clear()
        case .body(var chunk):
            guard head != nil else { return }
            if body.readableBytes + chunk.readableBytes > Self.maxBodyBytes {
                head = nil
                writeStatus(.payloadTooLarge, on: context)
                return
            }
            body.writeBuffer(&chunk)
        case .end:
            guard let request = head else { return }
            head = nil
            process(request, body: Data(body.readableBytesView), on: context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        keepAlive?.cancel()
        keepAlive = nil
        context.fireChannelInactive()
    }

    private func process(_ request: HTTPRequestHead, body: Data, on context: ChannelHandlerContext) {
        let path = request.uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.uri
        guard path.hasPrefix(MCPHTTPAccess.pathPrefix) else { return writeStatus(.notFound, on: context) }
        let botId = String(path.dropFirst(MCPHTTPAccess.pathPrefix.count))
        guard !botId.isEmpty, !botId.contains("/") else { return writeStatus(.notFound, on: context) }
        guard request.headers["Origin"].isEmpty else { return writeStatus(.forbidden, on: context) }
        guard request.headers["Authorization"].first == "Bearer \(token)" else { return writeStatus(.unauthorized, on: context) }
        // 不提供 server 主动推送的 GET 流，也没有会话可删
        guard request.method == .POST else { return writeStatus(.methodNotAllowed, on: context, extra: [("Allow", "POST")]) }

        let message = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        // 通知（没有 id）与客户端发来的响应只需确认收到
        guard let message, message["id"] != nil, message["method"] is String else {
            return writeStatus(.accepted, on: context)
        }
        let streams = message["method"] as? String == "tools/call"
            && request.headers["Accept"].contains { $0.contains("text/event-stream") }
        if streams { startStream(on: context) }

        let eventLoop = context.eventLoop
        let bound = NIOLoopBound(context, eventLoop: eventLoop)
        let handle = handle
        let sessionKey = request.headers[MCPHTTPAccess.sessionHeaderName].first
        Task { @MainActor in
            let response = await handle(botId, sessionKey, body)
            eventLoop.execute { self.finish(response, streamed: streams, on: bound.value) }
        }
    }

    private func startStream(on context: ChannelHandlerContext) {
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "text/event-stream")
        headers.add(name: "Cache-Control", value: "no-cache")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
        context.flush()
        let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
        keepAlive = context.eventLoop.scheduleRepeatedTask(initialDelay: Self.keepAliveInterval, delay: Self.keepAliveInterval) { [weak self] _ in
            guard let self else { return }
            self.writeChunk(": keep-alive\n\n", on: bound.value)
        }
    }

    private func finish(_ response: Data?, streamed: Bool, on context: ChannelHandlerContext) {
        keepAlive?.cancel()
        keepAlive = nil
        guard context.channel.isActive else { return }
        if streamed {
            if let response {
                writeChunk("event: message\ndata: \(String(decoding: response, as: UTF8.self))\n\n", on: context)
            }
            context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
            return
        }
        guard let response else { return writeStatus(.notFound, on: context) }
        var headers = HTTPHeaders()
        headers.add(name: "Content-Type", value: "application/json")
        headers.add(name: "Content-Length", value: String(response.count))
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .ok, headers: headers))), promise: nil)
        context.write(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(bytes: response)))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }

    private func writeChunk(_ text: String, on context: ChannelHandlerContext) {
        guard context.channel.isActive else { return }
        context.writeAndFlush(wrapOutboundOut(.body(.byteBuffer(context.channel.allocator.buffer(string: text)))), promise: nil)
    }

    private func writeStatus(_ status: HTTPResponseStatus, on context: ChannelHandlerContext, extra: [(String, String)] = []) {
        var headers = HTTPHeaders(extra)
        headers.add(name: "Content-Length", value: "0")
        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: status, headers: headers))), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
    }
}
