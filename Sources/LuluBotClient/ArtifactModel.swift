import Foundation
import LuluBotCore
import Observation

/// 类型筛选档位：固定三类已知制品，未知类型在「全部」中展示
public enum ArtifactKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case web
    case image
    case video

    public var id: String { rawValue }

    /// 筛选对应的制品类型；nil 表示不过滤
    public var kind: String? {
        switch self {
        case .all: return nil
        case .web: return ArtifactKind.web
        case .image: return ArtifactKind.image
        case .video: return ArtifactKind.video
        }
    }

    public var title: String {
        switch self {
        case .all: return L("全部", "All")
        case .web: return L("网页", "Web")
        case .image: return L("图片", "Images")
        case .video: return L("视频", "Videos")
        }
    }

    /// 筛选菜单选项图标（SF Symbol 名称）
    public var symbolName: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .web: return "globe"
        case .image: return "photo"
        case .video: return "video"
        }
    }
}

/// 制品卡片条目（跨服务器汇总后的单条制品，按 `(serverId, artifactId)` 唯一标识）
@MainActor
public struct ArtifactEntry<Models: ServerConversationModels>: Identifiable {
    public let id: String
    public let serverId: String
    public let serverName: String
    public let connection: ServerConnection<Models>
    public let meta: ArtifactMeta

    public init(
        id: String,
        serverId: String,
        serverName: String,
        connection: ServerConnection<Models>,
        meta: ArtifactMeta
    ) {
        self.id = id
        self.serverId = serverId
        self.serverName = serverName
        self.connection = connection
        self.meta = meta
    }
}

public extension ArtifactReference {
    /// 解析制品文件资源引用：显式带资源路径时原样使用，否则优先取对应版本入口文件
    func resolvedFileReference(meta: ArtifactMeta?) -> ArtifactReference {
        if assetPath != nil { return self }
        if let fileRef = meta?.fileReference(version: version) { return fileRef }
        return self
    }
}

/// 制品在界面上的呈现方式：按 kind 分派，已知三类各有封面样式，未知类型走通用文件卡，便于后续扩展
public enum ArtifactPresentation: Equatable, Sendable {
    case web
    case image
    case video
    case file(kind: String)

    public init(kind: String) {
        switch kind {
        case ArtifactKind.web: self = .web
        case ArtifactKind.image: self = .image
        case ArtifactKind.video: self = .video
        default: self = .file(kind: kind)
        }
    }

    public var kindLabel: String {
        switch self {
        case .web: return L("网页", "Web")
        case .image: return L("图片", "Image")
        case .video: return L("视频", "Video")
        case .file: return L("文件", "File")
        }
    }

    public var symbolName: String {
        switch self {
        case .web: return "safari"
        case .image: return "photo"
        case .video: return "video"
        case .file: return "doc"
        }
    }
}

/// 制品页状态模型（Mac 与 iOS 共用）：搜索词、类型筛选、可选服务器筛选与跨服汇总过滤，
/// 由各端页面持有，顶栏筛选菜单、搜索框与内容网格共用
@MainActor
@Observable
public final class ArtifactModel<Models: ServerConversationModels> {
    /// 所属连接池（提供多服务器连接与快照）
    public let pool: ServerConnectionPool<Models>
    /// 仅展示指定服务器的制品；nil 表示汇总全部服务器（与全局服务器筛选共享）；相等写入不触发观察通知
    public var selectedServerId: String? {
        get { storedSelectedServerId }
        set {
            guard storedSelectedServerId != newValue else { return }
            storedSelectedServerId = newValue
        }
    }
    /// 服务器筛选的实际存储（由 selectedServerId 去重写入）
    private var storedSelectedServerId: String?
    /// 搜索框实时输入
    public var searchText = ""
    /// 当前选中的类型筛选
    public var selectedKind: ArtifactKindFilter = .all
    /// 当前排序方式（相等写入不触发观察通知）
    public var sortOrder: ArtifactSortOrder {
        get { storedSortOrder }
        set {
            guard storedSortOrder != newValue else { return }
            storedSortOrder = newValue
        }
    }
    /// 排序方式的实际存储（由 sortOrder 去重写入）
    private var storedSortOrder: ArtifactSortOrder

    public init(
        pool: ServerConnectionPool<Models>,
        selectedServerId: String? = nil,
        sortOrder: ArtifactSortOrder = .recentUpdated
    ) {
        self.pool = pool
        storedSelectedServerId = selectedServerId
        storedSortOrder = sortOrder
    }

    /// 当前全部服务器连接
    public var connections: [ServerConnection<Models>] { pool.connections }

    /// 是否展示服务器名（多服务器且未按单服筛选时展示）
    public var showsServerName: Bool { connections.count >= 2 && selectedServerId == nil }

    /// 是否展示 Bot 名（汇总时展示）
    public var showsBotName: Bool { true }

    /// 是否仍在等待首份快照（展示骨架卡片）
    public var isWaitingForSnapshot: Bool {
        if connections.isEmpty { return false }
        if let selectedServerId {
            guard let connection = connections.first(where: { $0.id == selectedServerId }) else { return false }
            return !connection.session.mirror.hasLoadedSnapshot
        }
        return connections.contains { !$0.session.mirror.hasLoadedSnapshot }
    }

    /// 跨服务器汇总后的全量制品（复用共享排序算法，条目 id 以 `serverId::artifactId` 区分）
    public var allEntries: [ArtifactEntry<Models>] {
        let rawEntries = connections.flatMap { connection in
            if let selectedServerId, connection.id != selectedServerId { return [ArtifactEntry<Models>]() }
            let serverName = connection.displayName
            return connection.session.mirror.artifacts.map { meta in
                ArtifactEntry(
                    id: "\(connection.id)::\(meta.id)",
                    serverId: connection.id,
                    serverName: serverName,
                    connection: connection,
                    meta: meta
                )
            }
        }
        let mappedOrder: ProjectSortOrder = switch sortOrder {
        case .recentUpdated: .recentActivity
        case .createdAt: .createdAt
        case .name: .name
        }
        return ProjectSorting.sort(rawEntries, order: mappedOrder) { entry in
            ProjectSorting.SortKey(
                id: entry.id,
                name: entry.meta.title,
                createdAt: entry.meta.createdAt,
                lastActiveAt: entry.meta.updatedAt
            )
        }
    }

    /// 去除首尾空白后的搜索词（空态判定用）
    public var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 搜索过滤后的制品（未按类型 chip 筛选）
    public var searchMatchedEntries: [ArtifactEntry<Models>] {
        let query = trimmedSearchText.lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter { entry in
            entry.meta.title.lowercased().contains(query)
                || entry.meta.id.lowercased().contains(query)
                || (entry.meta.description?.lowercased().contains(query) ?? false)
                || (entry.meta.botName?.lowercased().contains(query) ?? false)
                || (connections.count >= 2 && entry.serverName.lowercased().contains(query))
        }
    }

    /// 再按类型 chip 过滤后的待展示制品
    public var visibleEntries: [ArtifactEntry<Models>] {
        guard let kind = selectedKind.kind else { return searchMatchedEntries }
        return searchMatchedEntries.filter { $0.meta.kind == kind }
    }

    /// 指定类型在当前搜索条件下的数量（「全部」为搜索命中总数）
    public func count(for option: ArtifactKindFilter) -> Int {
        guard let kind = option.kind else { return searchMatchedEntries.count }
        return searchMatchedEntries.filter { $0.meta.kind == kind }.count
    }
}
