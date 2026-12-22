import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 会话模型缓存的跨端抽象：由 `LuluBotDesign.ConversationModels` 实现，避免共享层反向依赖 UI 模块
@MainActor
public protocol ServerConversationModels: AnyObject {
    init(mirror: EngineMirror, remoteFiles: RemoteFiles, chatFontSize: ChatFontSize, showsReplyActions: Bool)
    func apply(_ event: EngineEvent)
    func invalidateRendering(chatFontSize: ChatFontSize)
    var earlierHistoryLoader: (@MainActor (String, String?, Int) async -> TaskHistoryPage?)? { get set }
}

/// 单台服务器的连接封装（Mac 与 iOS 共用）：持有地址、会话与各会话对话模型
@MainActor
@Observable
public final class ServerConnection<Models: ServerConversationModels> {
    /// 规范化后的服务器标识
    public let id: String
    /// 用户配置的服务器地址（原始地址）
    public let address: String
    /// 展示名（本机或 host 第一段）
    public let displayName: String
    /// 解析后的连接端点
    public let endpoint: EngineEndpoint
    /// 连接会话（镜像、草稿与操作入口）
    public let session: EngineSession
    /// 各会话对话模型缓存
    public let conversationModels: Models

    /// 镜像事件写入并同步到会话模型后回调（changed：镜像是否变化）
    @ObservationIgnored public var onEvent: ((EngineEvent, _ changed: Bool) -> Void)?
    /// 握手完成并进入可发请求状态时回调
    @ObservationIgnored public var onConnected: (() -> Void)?
    /// 首份快照（含本地缓存恢复）加载完成时回调
    @ObservationIgnored public var onSnapshotLoaded: (() -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 Mac App）
    @ObservationIgnored public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?

    /// 按地址解析连接端点：本机走 unix socket，远程解析 host:port
    public static func endpoint(for address: String) -> EngineEndpoint? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if ServerIdentifier.normalize(trimmed) == ServerIdentifier.local {
            return .unix(path: EngineProtocol.socketURL().path)
        }
        return EngineEndpoint.webSocket(parsing: trimmed, defaultPort: EngineProtocol.defaultPort)
    }

    public init(
        address: String,
        endpoint: EngineEndpoint,
        clientKind: ClientKind = .app,
        cache: SnapshotCache? = nil,
        draftStore: DraftStore? = nil,
        chatFontSize: ChatFontSize = .medium,
        showsReplyActions: Bool = true,
        serverURL: URL? = nil,
        onEvent: ((EngineEvent, Bool) -> Void)? = nil,
        onConnected: (() -> Void)? = nil,
        onSnapshotLoaded: (() -> Void)? = nil,
        onInvoke: ((SystemActionRequest) async -> SystemActionResponse)? = nil
    ) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        self.address = trimmed
        self.id = ServerIdentifier.normalize(trimmed)
        self.displayName = ServerIdentifier.displayName(for: trimmed)
        self.endpoint = endpoint
        self.onEvent = onEvent
        self.onConnected = onConnected
        self.onSnapshotLoaded = onSnapshotLoaded
        self.onInvoke = onInvoke

        let client = EngineClient(endpoint: endpoint, serverURL: serverURL, kind: clientKind)
        let remoteFiles = RemoteFiles()
        let session = EngineSession(client: client, cache: cache, draftStore: draftStore, remoteFiles: remoteFiles)
        let models = Models(mirror: session.mirror, remoteFiles: remoteFiles, chatFontSize: chatFontSize, showsReplyActions: showsReplyActions)
        self.session = session
        self.conversationModels = models
        models.earlierHistoryLoader = { [session] (conversationId: String, beforeTaskId: String?, limit: Int) -> TaskHistoryPage? in
            guard case .taskHistory(let page) = try? await session.request(.taskHistory(
                conversationId: conversationId, beforeTaskId: beforeTaskId, limit: limit
            )) else { return nil }
            return page
        }
        session.onEvent = { [weak self] (event: EngineEvent, changed: Bool) in
            guard let self else { return }
            if changed { self.conversationModels.apply(event) }
            self.onEvent?(event, changed)
        }
        session.onConnected = { [weak self] in self?.onConnected?() }
        session.onSnapshotLoaded = { [weak self] in self?.onSnapshotLoaded?() }
        session.onInvoke = { [weak self] (request: SystemActionRequest) async -> SystemActionResponse in
            guard let handler = self?.onInvoke else {
                return SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
            }
            return await handler(request)
        }
    }

    /// 开始连接
    public func start() {
        session.start()
    }

    /// 立即重连并按事件位置补发
    public func reconnect() {
        session.reconnect()
    }

    /// 进入后台：落盘缓存并安静挂起连接
    public func pause() {
        session.saveCache()
        session.client.pause()
    }

    /// 断开且不再重连
    public func stop() {
        session.client.stop()
    }

    public var isConnectionReady: Bool { session.isConnectionReady }

    /// 当前连接是否已建立并可操作（远程需握手完成，本机需连接就绪）
    public var isConnected: Bool {
        session.isRemote ? session.remoteConnected == true : session.isConnectionReady
    }

    /// 是否有在途发送或语音识别任务（期间避免重连打断）
    public var hasInFlightSend: Bool {
        !session.sendingConversationIds.isEmpty || !session.transcribingConversationIds.isEmpty
    }

    public var totalUnreadCount: Int { session.mirror.totalUnreadCount }

    /// 搜索本服务器的会话消息（含历史话题归档），失败返回 nil
    public func searchMessages(query: String, conversationId: String? = nil, limit: Int? = nil) async -> SearchMessagesPage? {
        guard case .searchMessages(let page) = try? await session.request(.searchMessages(
            query: query, conversationId: conversationId, limit: limit
        )) else { return nil }
        return page
    }
}
