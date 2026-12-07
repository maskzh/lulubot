import Foundation
import LuluBotCore
import LuluBotKit
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOWebSocket

/// 监听 unix socket 与可选的 WebSocket（同端口顺带托管 `/a/...` 沙箱 Artifacts）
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

    static func bindWebSocket(
        host: String,
        port: Int,
        artifactStore: ArtifactStore? = nil,
        onAccept: @escaping Accept
    ) throws -> Channel {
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
                let httpHandler = ArtifactHTTPHandler(store: artifactStore)
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: (upgraders: [upgrader], completionHandler: { _ in
                        channel.pipeline.removeHandler(httpHandler, promise: nil)
                    })
                ).flatMap { channel.pipeline.addHandler(httpHandler) }
            }
            .bind(host: host, port: port)
            .wait()
    }
}
