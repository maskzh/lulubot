import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 跨服会话条目：所属服务器连接、对话目标与跨服引用（统一列表排序用）
@MainActor
public struct ServerConversationItem<Models: ServerConversationModels> {
    public let ref: ConversationRef
    public let connection: ServerConnection<Models>
    public let target: ChatTarget

    public init(ref: ConversationRef, connection: ServerConnection<Models>, target: ChatTarget) {
        self.ref = ref
        self.connection = connection
        self.target = target
    }
}

/// 跨服项目条目：所属服务器连接、项目与其概览摘要
@MainActor
public struct ServerProjectItem<Models: ServerConversationModels> {
    public let connection: ServerConnection<Models>
    public let project: Project
    public let overview: ProjectOverview

    public var id: String { "\(connection.id)|\(project.id)" }

    public init(connection: ServerConnection<Models>, project: Project, overview: ProjectOverview) {
        self.connection = connection
        self.project = project
        self.overview = overview
    }
}

/// 有序的多服务器连接池（Mac 与 iOS 共用）：增量同步地址列表，未变动的连接保持不断开
@MainActor
@Observable
public final class ServerConnectionPool<Models: ServerConversationModels> {
    /// 当前有序连接列表
    public private(set) var connections: [ServerConnection<Models>] = []

    /// 任一连接发生事件时的统一回调
    @ObservationIgnored public var onEvent: ((_ serverId: String, _ event: EngineEvent, _ changed: Bool) -> Void)?
    /// 任一连接握手完成时的统一回调
    @ObservationIgnored public var onConnected: ((_ serverId: String) -> Void)?
    /// 任一连接首份快照加载完成时的统一回调
    @ObservationIgnored public var onSnapshotLoaded: ((_ serverId: String) -> Void)?
    /// 任一连接收到系统能力调用时的统一回调
    @ObservationIgnored public var onInvoke: ((_ serverId: String, _ request: SystemActionRequest) async -> SystemActionResponse)?

    @ObservationIgnored private let clientKind: ClientKind
    @ObservationIgnored private let cache: SnapshotCache?
    @ObservationIgnored private let draftStore: DraftStore?
    @ObservationIgnored private let chatFontSize: ChatFontSize
    @ObservationIgnored private let showsReplyActions: Bool
    @ObservationIgnored private let serverURL: URL?

    public init(
        clientKind: ClientKind = .app,
        cache: SnapshotCache? = nil,
        draftStore: DraftStore? = nil,
        chatFontSize: ChatFontSize = .medium,
        showsReplyActions: Bool = true,
        serverURL: URL? = nil
    ) {
        self.clientKind = clientKind
        self.cache = cache
        self.draftStore = draftStore
        self.chatFontSize = chatFontSize
        self.showsReplyActions = showsReplyActions
        self.serverURL = serverURL
    }

    /// 按规范化 serverId 查找连接
    public func connection(for serverId: String) -> ServerConnection<Models>? {
        let id = ServerIdentifier.normalize(serverId)
        guard !id.isEmpty else { return nil }
        return connections.first { $0.id == id }
    }

    /// 按跨服会话引用查找连接
    public func connection(for ref: ConversationRef) -> ServerConnection<Models>? {
        connection(for: ref.serverId)
    }

    /// 增量同步地址列表：复用未变动的连接，停掉移除的连接，新建并启动新增的连接，按输入顺序去重
    @discardableResult
    public func sync(addresses: [String]) -> [ServerConnection<Models>] {
        var desired: [(id: String, address: String)] = []
        var seen: Set<String> = []
        for raw in addresses {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let id = ServerIdentifier.normalize(trimmed)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            guard ServerConnection<Models>.endpoint(for: trimmed) != nil else { continue }
            desired.append((id, trimmed))
        }
        let desiredIds = Set(desired.map(\.id))
        var existingById: [String: ServerConnection<Models>] = [:]
        for connection in connections {
            if desiredIds.contains(connection.id) {
                existingById[connection.id] = connection
            } else {
                connection.stop()
            }
        }
        var next: [ServerConnection<Models>] = []
        var toStart: [ServerConnection<Models>] = []
        for item in desired {
            if let existing = existingById.removeValue(forKey: item.id) {
                next.append(existing)
                continue
            }
            if let created = makeConnection(address: item.address) {
                next.append(created)
                toStart.append(created)
            }
        }
        connections = next
        for connection in toStart { connection.start() }
        return next
    }

    /// 新增一台服务器并启动连接；已存在时直接返回已有连接
    @discardableResult
    public func add(address: String) -> ServerConnection<Models>? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let id = ServerIdentifier.normalize(trimmed)
        if let existing = connection(for: id) { return existing }
        guard let created = makeConnection(address: trimmed) else { return nil }
        connections.append(created)
        created.start()
        return created
    }

    /// 移除一台服务器并停掉其连接；返回被移除的连接
    @discardableResult
    public func remove(serverId: String) -> ServerConnection<Models>? {
        let id = ServerIdentifier.normalize(serverId)
        guard let index = connections.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = connections.remove(at: index)
        removed.stop()
        return removed
    }

    /// 重连所有未就绪、未被拒绝且没有在途发送/录音的连接
    public func reconnectUnhealthy() {
        for connection in connections where !connection.isConnectionReady
            && connection.session.remoteRejection == nil
            && !connection.hasInFlightSend {
            connection.reconnect()
        }
    }

    /// 当前任一连接正在进行的远程文件下载（用于顶部统一加载胶囊）
    public var activeDownload: (serverId: String, download: RemoteFiles.ActiveDownload)? {
        for connection in connections {
            if let download = connection.session.remoteFiles.activeDownload {
                return (connection.id, download)
            }
        }
        return nil
    }

    /// 取消指定服务器的在途文件下载
    public func cancelActiveDownload(serverId: String) {
        connection(for: serverId)?.session.remoteFiles.cancelActiveDownload()
    }

    /// 进入后台：全部连接落盘缓存并挂起
    public func pauseAll() {
        for connection in connections { connection.pause() }
    }

    /// 跨服活跃项目（含归档中；按连接顺序，单连接内保持创建时间升序）
    public func activeProjectItems() -> [ServerProjectItem<Models>] {
        connections.flatMap { connection -> [ServerProjectItem<Models>] in
            let mirror = connection.session.mirror
            return mirror.activeProjects.compactMap { project in
                mirror.projectOverview(projectId: project.id).map {
                    ServerProjectItem(connection: connection, project: project, overview: $0)
                }
            }
        }
    }

    /// 跨服活跃项目（iOS 项目 Tab 用）：按项目开放话题最新活跃时间倒序，
    /// 无活跃时间的项目沉底并按创建时间倒序（平局按复合 id）；等你确认项目不置顶跳位
    public func activeProjectItemsByRecentActivity() -> [ServerProjectItem<Models>] {
        let entries = connections.flatMap { connection -> [(item: ServerProjectItem<Models>, latest: Date?)] in
            let mirror = connection.session.mirror
            return mirror.activeProjects.compactMap { project in
                guard let overview = mirror.projectOverview(projectId: project.id) else { return nil }
                let latest = mirror.projectThreads(projectId: project.id).map(\.lastActiveAt).max()
                return (ServerProjectItem(connection: connection, project: project, overview: overview), latest)
            }
        }
        return entries.sorted { lhs, rhs in
            switch (lhs.latest, rhs.latest) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
            if lhs.item.project.createdAt != rhs.item.project.createdAt {
                return lhs.item.project.createdAt > rhs.item.project.createdAt
            }
            return lhs.item.id < rhs.item.id
        }.map(\.item)
    }

    /// 跨服已归档项目（按连接顺序；单连接内最近归档在前）
    public func archivedProjectItems() -> [ServerProjectItem<Models>] {
        connections.flatMap { connection -> [ServerProjectItem<Models>] in
            let mirror = connection.session.mirror
            return mirror.archivedProjects.compactMap { project in
                mirror.projectOverview(projectId: project.id).map {
                    ServerProjectItem(connection: connection, project: project, overview: $0)
                }
            }
        }
    }

    /// 跨服会话列表（Mac 与 iOS 共用）：置顶优先，组内按最近更新时间倒序，无消息或同时间保持原顺序
    public func sortedConversations() -> [ServerConversationItem<Models>] {
        let items = connections.flatMap { connection -> [ServerConversationItem<Models>] in
            let mirror = connection.session.mirror
            return mirror.railIds.compactMap(mirror.target(for:)).map { target in
                ServerConversationItem(
                    ref: ConversationRef(serverId: connection.id, conversationId: target.id),
                    connection: connection,
                    target: target
                )
            }
        }
        return EngineMirror.sortConversations(
            items,
            isPinned: { $0.connection.session.mirror.isPinned($0.target.id) },
            lastActivity: { $0.connection.session.mirror.lastActivity(forBot: $0.target.bot) }
        )
    }

    /// 停掉并清空全部连接
    public func stopAll() {
        for connection in connections { connection.stop() }
        connections.removeAll()
    }

    /// 所有连接未读数之和
    public var totalUnreadCount: Int {
        connections.reduce(0) { $0 + $1.totalUnreadCount }
    }

    private func makeConnection(address: String) -> ServerConnection<Models>? {
        guard let endpoint = ServerConnection<Models>.endpoint(for: address) else { return nil }
        let serverId = ServerIdentifier.normalize(address)
        return ServerConnection<Models>(
            address: address,
            endpoint: endpoint,
            clientKind: clientKind,
            cache: cache,
            draftStore: draftStore,
            chatFontSize: chatFontSize,
            showsReplyActions: showsReplyActions,
            serverURL: serverURL,
            onEvent: { [weak self] event, changed in
                self?.onEvent?(serverId, event, changed)
            },
            onConnected: { [weak self] in
                self?.onConnected?(serverId)
            },
            onSnapshotLoaded: { [weak self] in
                self?.onSnapshotLoaded?(serverId)
            },
            onInvoke: { [weak self] request in
                guard let handler = self?.onInvoke else {
                    return SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
                }
                return await handler(serverId, request)
            }
        )
    }
}
