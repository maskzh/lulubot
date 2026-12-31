import Foundation
import LuluBotCore
import Observation

/// 全局搜索聚合模型（Mac 与 iOS 共用）：聚合活跃项目、制品与对话消息三组结果，
/// 项目与制品按 `HomeFilterState` 的服务器筛选即时匹配，对话消息复用 `ConversationSearchModel`
@MainActor
@Observable
public final class HomeSearchModel<Models: ServerConversationModels> {
    /// 所属连接池（提供跨服连接与项目 / 制品数据）
    public let pool: ServerConnectionPool<Models>
    /// 共享服务器筛选状态
    public let filter: HomeFilterState
    /// 对话消息搜索状态机（单聊与群聊）
    public let messageSearch: ConversationSearchModel<Models>
    /// 项目会话消息搜索状态机（项目页使用，独立请求避免与对话消息争抢结果条数）
    public let projectMessageSearch: ConversationSearchModel<Models>
    /// 当前搜索词（由搜索框双向绑定）
    public var query: String

    public init(
        pool: ServerConnectionPool<Models>,
        filter: HomeFilterState,
        initialQuery: String = "",
        debounce: Duration = ConversationSearchModel<Models>.defaultDebounce
    ) {
        self.pool = pool
        self.filter = filter
        self.query = initialQuery
        self.messageSearch = ConversationSearchModel<Models>(debounce: debounce)
        self.projectMessageSearch = ConversationSearchModel<Models>(debounce: debounce, projectsOnly: true)
    }

    init(
        pool: ServerConnectionPool<Models>,
        filter: HomeFilterState,
        messageSearch: ConversationSearchModel<Models>,
        projectMessageSearch: ConversationSearchModel<Models>? = nil,
        initialQuery: String = ""
    ) {
        self.pool = pool
        self.filter = filter
        self.query = initialQuery
        self.messageSearch = messageSearch
        self.projectMessageSearch = projectMessageSearch ?? ConversationSearchModel<Models>(projectsOnly: true)
    }

    /// 当前全部服务器连接
    public var connections: [ServerConnection<Models>] { pool.connections }

    /// 实际生效的服务器筛选
    public var activeServerId: String? { filter.activeServerId(in: connections) }

    /// 参与搜索的连接（沿用首页共享服务器筛选）
    public var filteredConnections: [ServerConnection<Models>] {
        filter.filteredConnections(from: connections)
    }

    /// 去除首尾空白后的搜索词
    public var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 是否正在搜索（搜索词非空）
    public var isSearchActive: Bool { !trimmedQuery.isEmpty }

    /// 搜索任务标识：查询词、服务器筛选或连接变化时重新发起消息搜索
    public var searchKey: String {
        "\(query)|\(filter.selectedServerId ?? "all")|\(filteredConnections.map(\.id).joined(separator: ","))"
    }

    /// 匹配的活跃项目（名称匹配 + 受服务器筛选约束）
    public var matchedProjects: [ServerProjectItem<Models>] {
        guard isSearchActive else { return [] }
        let needle = trimmedQuery
        let visibleIds = Set(filteredConnections.map(\.id))
        return pool.activeProjectItems().filter { item in
            visibleIds.contains(item.connection.id)
                && item.project.name.localizedCaseInsensitiveContains(needle)
        }
    }

    /// 匹配的制品（标题 / ID / 描述 / Bot / 服务器名匹配 + 受服务器筛选约束）
    public var matchedArtifacts: [ArtifactEntry<Models>] {
        guard isSearchActive else { return [] }
        let model = ArtifactModel(pool: pool, selectedServerId: activeServerId)
        model.searchText = trimmedQuery
        return model.searchMatchedEntries
    }

    /// 与当前搜索词一致的对话消息结果分组
    public var messageGroups: [MessageSearchGroup] {
        currentGroups(of: messageSearch).filter { $0.projectId == nil }
    }

    /// 与当前搜索词一致的项目会话消息结果分组（项目页使用；旧服务端不认项目范围时返回的私聊结果会被滤掉）
    public var projectMessageGroups: [MessageSearchGroup] {
        currentGroups(of: projectMessageSearch).filter { $0.projectId != nil }
    }

    /// 对话消息搜索是否仍在等待结果（防抖中或结果尚未对应当前查询词）
    public var isAwaitingMessageResults: Bool { isAwaiting(messageSearch) }

    /// 项目会话消息搜索是否仍在等待结果
    public var isAwaitingProjectMessageResults: Bool { isAwaiting(projectMessageSearch) }

    private func currentGroups(of search: ConversationSearchModel<Models>) -> [MessageSearchGroup] {
        search.resultsQuery == trimmedQuery ? search.groups : []
    }

    private func isAwaiting(_ search: ConversationSearchModel<Models>) -> Bool {
        isSearchActive && (search.isSearching || search.resultsQuery != trimmedQuery)
    }

    /// 三组结果是否全部为空
    public var isEmpty: Bool {
        matchedProjects.isEmpty && matchedArtifacts.isEmpty && messageGroups.isEmpty
    }

    /// 按当前搜索词与服务器筛选更新对话消息搜索
    public func update() async {
        await messageSearch.update(query: query, connections: filteredConnections)
    }

    /// 按当前搜索词与服务器筛选更新项目会话消息搜索
    public func updateProjectMessages() async {
        await projectMessageSearch.update(query: query, connections: filteredConnections)
    }
}
