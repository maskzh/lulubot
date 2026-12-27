import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 搜索 Tab 共享查询状态：原生 UISearchController 与 SwiftUI 结果列表双向绑定
@MainActor
@Observable
final class HomeSearchState {
    var query: String

    init() {
        self.query = Self.debugInitialQuery
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_SEARCH_QUERY 指定初始搜索词（截图验收用）
    private static var debugInitialQuery: String {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SEARCH_QUERY"] ?? ""
        #else
        ""
        #endif
    }
}

/// 首页搜索 Tab：对活跃项目与会话消息统一搜索，点击结果直接进入项目或定位消息
struct HomeSearchView: View {
    @Bindable var state: MobileState
    let searchState: HomeSearchState
    @Bindable var filter: HomeFilterState
    let onSelectConversation: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void

    @State private var messageSearch = ConversationSearchModel<ConversationModels>()

    /// 搜索框占位文案
    static let placeholder = L("搜索会话与项目", "Search Conversations & Projects")

    private var connections: [ServerConnection<ConversationModels>] { state.connections }

    /// 参与搜索的连接：沿用首页共享的服务器筛选
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        guard let serverId = filter.selectedServerId, connections.contains(where: { $0.id == serverId }) else {
            return connections
        }
        return connections.filter { $0.id == serverId }
    }

    var body: some View {
        let query = searchState.query
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearchActive = !trimmedQuery.isEmpty
        let projects = isSearchActive ? matchedProjects(trimmedQuery) : []
        let resultGroups = messageSearch.resultsQuery == trimmedQuery ? messageSearch.groups : []
        let isAwaitingResults = isSearchActive
            && (messageSearch.isSearching || messageSearch.resultsQuery != trimmedQuery)

        List {
            if isSearchActive {
                if !projects.isEmpty {
                    Section {
                        ForEach(projects, id: \.id) { item in
                            projectRow(item)
                        }
                    } header: {
                        Text(L("项目", "Projects"))
                            .textCase(nil)
                    }
                }
                ForEach(resultGroups) { group in
                    Section {
                        ForEach(group.hits) { hit in
                            hitRow(group, hit, query: trimmedQuery)
                        }
                    } header: {
                        SearchResultGroupHeader(group: group)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if !isSearchActive {
                ContentUnavailableView(
                    L("搜索", "Search"),
                    systemImage: "magnifyingglass",
                    description: Text(L("搜索会话消息与项目", "Search conversations, messages and projects"))
                )
            } else if projects.isEmpty && resultGroups.isEmpty {
                if isAwaitingResults {
                    ProgressView()
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
        }
        .task(id: searchTaskKey(query: trimmedQuery)) {
            await messageSearch.update(query: query, connections: filteredConnections)
        }
    }

    /// 搜索任务标识：查询词、服务器筛选或连接变化时重新发起搜索
    private func searchTaskKey(query: String) -> String {
        "\(query)|\(filter.selectedServerId ?? "all")|\(filteredConnections.map(\.id).joined(separator: ","))"
    }

    /// 按名称匹配所选服务器范围内的活跃项目
    private func matchedProjects(_ trimmedQuery: String) -> [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.activeProjectItems().filter { item in
            visibleIds.contains(item.connection.id)
                && item.project.name.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private func projectRow(_ item: ServerProjectItem<ConversationModels>) -> some View {
        Button {
            openProjectChat(item)
        } label: {
            ProjectListRow(
                project: item.project,
                subtitle: ProjectSubtitle.forOverview(item.overview),
                secondarySubtitle: ProjectSubtitle.secondaryForOverview(item.overview),
                unreadCount: item.overview.unreadCount,
                isBusy: item.overview.isBusy
            )
        }
        .buttonStyle(.plain)
        .tint(.primary)
    }

    /// 搜索命中项目：解析续聊话题并直接进入该项目聊天页
    private func openProjectChat(_ item: ServerProjectItem<ConversationModels>) {
        Task { @MainActor in
            guard let threadId = await item.connection.session.resumeProjectThread(for: item.project.id) else { return }
            onSelectConversation(ConversationRef(serverId: item.connection.id, conversationId: threadId))
        }
    }

    private func hitRow(_ group: MessageSearchGroup, _ hit: SearchMessageHit, query: String) -> some View {
        let canOpen = state.pool.connection(for: group.ref)?.session.mirror.target(for: group.ref.conversationId) != nil
        return Button {
            guard canOpen else { return }
            onLocateMessage(group.ref, hit.jumpTarget)
        } label: {
            MessageSearchHitRow(hit: hit, conversationName: group.name, query: query, isClosed: !canOpen)
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(!canOpen)
    }

}
