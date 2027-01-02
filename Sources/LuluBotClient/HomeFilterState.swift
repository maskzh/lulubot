import Foundation
import LuluBotCore
import Observation

/// 首页共享服务器筛选状态：Mac 与 iOS 的对话 / 项目 / 制品 / 搜索共用同一筛选口径
@MainActor
@Observable
public final class HomeFilterState {
    /// 所选服务器连接 id，nil 表示全部
    public var selectedServerId: String?

    public init(selectedServerId: String? = nil) {
        self.selectedServerId = selectedServerId
    }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部（nil）
    public func activeServerId<Models: ServerConversationModels>(
        in connections: [ServerConnection<Models>]
    ) -> String? {
        guard let selectedServerId,
              connections.contains(where: { $0.id == selectedServerId }) else { return nil }
        return selectedServerId
    }

    /// 参与展示 / 搜索的连接：未筛选时为全部服务器
    public func filteredConnections<Models: ServerConversationModels>(
        from connections: [ServerConnection<Models>]
    ) -> [ServerConnection<Models>] {
        guard let serverId = activeServerId(in: connections) else { return connections }
        return connections.filter { $0.id == serverId }
    }

    /// 按当前服务器筛选与指定排序方式返回跨服活跃项目列表（Mac 与 iOS 共用）
    public func activeProjectItems<Models: ServerConversationModels>(
        in pool: ServerConnectionPool<Models>,
        order: ListSortOrder,
        filter: ListStatusFilter = .all
    ) -> [ServerProjectItem<Models>] {
        let visibleIds = Set(filteredConnections(from: pool.connections).map(\.id))
        return pool.sortedActiveProjectItems(order: order, filter: filter).filter { visibleIds.contains($0.connection.id) }
    }

    /// 按当前服务器筛选、排序方式与状态筛选返回跨服对话列表（Mac 与 iOS 共用）
    public func activeConversationItems<Models: ServerConversationModels>(
        in pool: ServerConnectionPool<Models>,
        order: ListSortOrder,
        filter: ListStatusFilter = .all
    ) -> [ServerConversationItem<Models>] {
        let visibleIds = Set(filteredConnections(from: pool.connections).map(\.id))
        return pool.sortedConversations(order: order, filter: filter).filter { visibleIds.contains($0.connection.id) }
    }

    /// 按当前服务器筛选统计私聊对话未读总数
    public func chatUnreadCount<Models: ServerConversationModels>(
        in connections: [ServerConnection<Models>]
    ) -> Int {
        filteredConnections(from: connections).reduce(0) { $0 + $1.chatUnreadCount }
    }

    /// 按当前服务器筛选统计活跃项目未读总数
    public func projectUnreadCount<Models: ServerConversationModels>(
        in connections: [ServerConnection<Models>]
    ) -> Int {
        filteredConnections(from: connections).reduce(0) { $0 + $1.projectUnreadCount }
    }

    /// 是否已按具体服务器筛选（非「全部」）
    public func isActive<Models: ServerConversationModels>(
        in connections: [ServerConnection<Models>]
    ) -> Bool {
        activeServerId(in: connections) != nil
    }

    /// 单服或已按某台服务器筛选时返回该单台连接，多服汇总或无连接返回 nil（用于顶栏/底栏服务器状态联动）
    public func focusedConnection<Models: ServerConversationModels>(
        in connections: [ServerConnection<Models>]
    ) -> ServerConnection<Models>? {
        if let activeId = activeServerId(in: connections) {
            return connections.first { $0.id == activeId }
        }
        return connections.count == 1 ? connections.first : nil
    }

    /// 连接列表变化时清理失效筛选
    public func reconcile<Models: ServerConversationModels>(
        with connections: [ServerConnection<Models>]
    ) {
        if let selectedServerId, !connections.contains(where: { $0.id == selectedServerId }) {
            self.selectedServerId = nil
        }
    }
}
