import Foundation
import LuluBotKit
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// 监听 unix socket 与可选的 WebSocket
enum EngineListener {
    typealias Accept = @MainActor @Sendable (FrameConnection) -> Void

    static func bindUnix(path: String, onAccept: @escaping Accept) throws -> Channel {
        try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let connection = FrameConnection(channel: channel, isRemote: false)
                DispatchQueue.main.async { MainActor.assumeIsolated { onAccept(connection) } }
                return channel.pipeline.addHandlers(FrameHandlers.lineFramed(connection))
            }
            .bind(unixDomainSocketPath: path, cleanupExistingSocketFile: true)
            .wait()
    }

    static func bindWebSocket(host: String, port: Int, onAccept: @escaping Accept) throws -> Channel {
        try ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { channel in
                let upgrader = NIOWebSocketServerUpgrader(
                    maxFrameSize: EngineEndpoint.maxFrameSize,
                    shouldUpgrade: { channel, head in
                        channel.eventLoop.makeSucceededFuture(head.uri == EngineEndpoint.webSocketPath ? HTTPHeaders() : nil)
                    },
                    upgradePipelineHandler: { channel, _ in
                        let connection = FrameConnection(channel: channel, isRemote: true)
                        DispatchQueue.main.async { MainActor.assumeIsolated { onAccept(connection) } }
                        return channel.pipeline.addHandlers(FrameHandlers.webSocketFramed(connection, isClient: false))
                    }
                )
                let rejecter = PlainHTTPRejecter()
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in
                        channel.pipeline.removeHandler(rejecter, promise: nil)
                    })
                ).flatMap { channel.pipeline.addHandler(rejecter) }
            }
            .bind(host: host, port: port)
            .wait()
    }
}

/// 普通 HTTP 请求回 426
final class PlainHTTPRejecter: ChannelInboundHandler, RemovableChannelHandler, Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .end = unwrapInboundIn(data) else { return }
        var headers = HTTPHeaders()
        headers.add(name: "Content-Length", value: "0")
        headers.add(name: "Connection", value: "close")
        let head = HTTPResponseHead(version: .http1_1, status: .upgradeRequired, headers: headers)
        context.write(wrapOutboundOut(.head(head)), promise: nil)
        context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
        context.close(promise: nil)
    }
}
