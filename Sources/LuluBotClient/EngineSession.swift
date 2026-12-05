import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 到 lulubot-server 的一条连接会话：持有客户端，把快照与事件写进镜像，记录远程连接状态（Mac 与 iOS 共用）
@MainActor
@Observable
public final class EngineSession {
    public let mirror = EngineMirror()
    /// 各会话的输入草稿（换 server 时保留）
    public let drafts = ComposerDrafts()
    @ObservationIgnored public private(set) var client: EngineClient
    /// 是否连接远程 server
    public private(set) var isRemote = false
    /// 远程连接状态（nil 为连接中或本机）
    public private(set) var remoteConnected: Bool?
    /// 远程握手被拒的原因
    public private(set) var remoteRejection: String?

    /// 事件写入镜像后回调（changed：镜像是否变化；通知、提示类事件恒为 false）；快照按事件拆开逐个回调
    @ObservationIgnored public var onEvent: ((EngineEvent, _ changed: Bool) -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 Mac App）
    @ObservationIgnored public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?

    public init(client: EngineClient) {
        self.client = client
    }

    /// 开始连接（回调设置好之后调用）
    public func start() {
        attach(client)
    }

    /// 换一个 server：断开旧连接，等新快照到达前保留旧镜像
    public func replaceClient(_ next: EngineClient) {
        client.stop()
        client = next
        mirror.hasLoadedSnapshot = false
        attach(next)
    }

    @discardableResult
    public func request(_ request: EngineRequest) async throws -> EngineReply {
        try await client.request(request)
    }

    private func attach(_ client: EngineClient) {
        isRemote = client.endpoint.isRemote
        remoteConnected = nil
        remoteRejection = nil
        client.onRejected = { [weak self] reason in
            self?.remoteRejection = reason
            self?.remoteConnected = false
        }
        client.onConnectionChange = { [weak self] connected in
            guard let self, self.isRemote else { return }
            self.remoteConnected = connected
        }
        client.onSnapshot = { [weak self] snapshot in
            guard let self else { return }
            for event in snapshot.events { self.handle(event) }
            self.mirror.hasLoadedSnapshot = true
        }
        client.onEvent = { [weak self] event in self?.handle(event) }
        client.onInvoke = { [weak self] request in
            await self?.onInvoke?(request)
                ?? SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
        }
        client.start()
    }

    private func handle(_ event: EngineEvent) {
        let changed = mirror.apply(event)
        onEvent?(event, changed)
    }
}
