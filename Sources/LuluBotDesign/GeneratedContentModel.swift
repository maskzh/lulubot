import Foundation
import LuluBotClient
import LuluBotCore
import Observation

/// 按 Bot 过滤生成内容列表的限定条件（从聊天页「更多」进入时只展示该 Bot 的生成内容）
public struct GeneratedContentBotFilter: Equatable, Sendable {
    /// 所属服务器连接标识
    public let serverId: String
    /// Bot 标识
    public let botId: String
    /// Bot 名称（页面标题与空态文案展示）
    public let botName: String

    public init(serverId: String, botId: String, botName: String) {
        self.serverId = serverId
        self.botId = botId
        self.botName = botName
    }
}

/// 类型筛选档位：固定三类已知内容，未知类型在「全部」中展示
public enum GeneratedContentKindFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case web
    case image
    case video

    public var id: String { rawValue }

    /// 筛选对应的内容类型；nil 表示不过滤
    public var kind: String? {
        switch self {
        case .all: return nil
        case .web: return GeneratedContentKind.web
        case .image: return GeneratedContentKind.image
        case .video: return GeneratedContentKind.video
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

/// 生成内容卡片条目（跨服务器汇总后的单条内容）
@MainActor
public struct GeneratedContentEntry: Identifiable {
    public let id: String
    public let serverId: String
    public let serverName: String
    public let connection: ServerConnection<ConversationModels>
    public let meta: GeneratedContentMeta

    public init(
        id: String,
        serverId: String,
        serverName: String,
        connection: ServerConnection<ConversationModels>,
        meta: GeneratedContentMeta
    ) {
        self.id = id
        self.serverId = serverId
        self.serverName = serverName
        self.connection = connection
        self.meta = meta
    }
}

/// 生成内容在界面上的呈现方式：按 kind 分派，已知三类各有封面样式，未知类型走通用文件卡，便于后续扩展
public enum GeneratedContentPresentation: Equatable, Sendable {
    case web
    case image
    case video
    case file(kind: String)

    public init(kind: String) {
        switch kind {
        case GeneratedContentKind.web: self = .web
        case GeneratedContentKind.image: self = .image
        case GeneratedContentKind.video: self = .video
        default: self = .file(kind: kind)
        }
    }

    public var kindLabel: String {
        switch self {
        case .web: return L("网页", "Web")
        case .image: return L("图片", "Image")
        case .video: return L("视频", "Video")
        case .file(let kind):
            let trimmed = kind.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L("生成内容", "Content") : trimmed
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

/// 生成内容页状态模型（Mac 与 iOS 共用）：搜索词、类型筛选与跨服汇总过滤，由各端页面持有，顶栏筛选菜单、搜索框与内容网格共用
@MainActor
@Observable
public final class GeneratedContentModel {
    /// 所属连接池（提供多服务器连接与快照）
    public let pool: ServerConnectionPool<ConversationModels>
    /// 按 Bot 限定的条件（nil 表示汇总全部）
    public let filter: GeneratedContentBotFilter?
    /// 搜索框实时输入
    public var searchText = ""
    /// 当前选中的类型筛选
    public var selectedKind: GeneratedContentKindFilter = .all

    public init(pool: ServerConnectionPool<ConversationModels>, filter: GeneratedContentBotFilter?) {
        self.pool = pool
        self.filter = filter
    }

    /// 当前全部服务器连接
    public var connections: [ServerConnection<ConversationModels>] { pool.connections }

    /// 是否展示服务器名（按 Bot 限定时只来自单台服务器，不展示）
    public var showsServerName: Bool { filter == nil && connections.count >= 2 }

    /// 是否展示 Bot 名（跨 Bot 汇总时才需要）
    public var showsBotName: Bool { filter == nil }

    /// 是否仍在等待首份快照（展示骨架卡片）
    public var isWaitingForSnapshot: Bool {
        if connections.isEmpty { return false }
        if let filter {
            guard let connection = connections.first(where: { $0.id == filter.serverId }) else { return false }
            return !connection.session.mirror.hasLoadedSnapshot
        }
        return connections.contains { !$0.session.mirror.hasLoadedSnapshot }
    }

    /// 跨服务器汇总后的全量生成内容（按最近更新时间倒序）
    public var allEntries: [GeneratedContentEntry] {
        connections.flatMap { connection in
            if let filter, connection.id != filter.serverId { return [GeneratedContentEntry]() }
            let serverName = connection.displayName
            return connection.session.mirror.generatedContents.compactMap { meta in
                if let filter {
                    // 优先按 botId 精确匹配；历史数据缺 botId 时退回按 botName 匹配
                    let matches = meta.botId.map { $0 == filter.botId } ?? (meta.botName == filter.botName)
                    guard matches else { return nil }
                }
                return GeneratedContentEntry(
                    id: "\(connection.id)::\(meta.id)",
                    serverId: connection.id,
                    serverName: serverName,
                    connection: connection,
                    meta: meta
                )
            }
        }
        .sorted { $0.meta.updatedAt > $1.meta.updatedAt }
    }

    /// 去除首尾空白后的搜索词（空态判定用）
    public var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 搜索过滤后的内容（未按类型 chip 筛选）
    public var searchMatchedEntries: [GeneratedContentEntry] {
        let query = trimmedSearchText.lowercased()
        guard !query.isEmpty else { return allEntries }
        return allEntries.filter { entry in
            entry.meta.title.lowercased().contains(query)
                || entry.meta.id.lowercased().contains(query)
                || (entry.meta.description?.lowercased().contains(query) ?? false)
                || (entry.meta.botName?.lowercased().contains(query) ?? false)
                || (showsServerName && entry.serverName.lowercased().contains(query))
        }
    }

    /// 再按类型 chip 过滤后的待展示内容
    public var visibleEntries: [GeneratedContentEntry] {
        guard let kind = selectedKind.kind else { return searchMatchedEntries }
        return searchMatchedEntries.filter { $0.meta.kind == kind }
    }

    /// 指定类型在当前搜索条件下的数量（「全部」为搜索命中总数）
    public func count(for option: GeneratedContentKindFilter) -> Int {
        guard let kind = option.kind else { return searchMatchedEntries.count }
        return searchMatchedEntries.filter { $0.meta.kind == kind }.count
    }
}
