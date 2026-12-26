import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 首页搜索 Tab：对活跃项目与会话消息统一搜索，点击结果直接进入项目或定位消息
struct HomeSearchView: View {
    @Bindable var state: MobileState
    @Bindable var filter: HomeFilterState
    let onSelectConversation: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void

    @State private var query = Self.debugInitialQuery
    @State private var messageSearch = ConversationSearchModel<ConversationModels>()

    /// 搜索框占位文案
    private static let placeholder = L("搜索会话与项目", "Search Conversations & Projects")

    /// 调试构建：环境变量 LULUBOT_DEBUG_SEARCH_QUERY 指定初始搜索词（截图验收用）
    private static var debugInitialQuery: String {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SEARCH_QUERY"] ?? ""
        #else
        ""
        #endif
    }

    private var connections: [ServerConnection<ConversationModels>] { state.connections }

    /// 参与搜索的连接：沿用首页共享的服务器筛选
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        guard let serverId = filter.selectedServerId, connections.contains(where: { $0.id == serverId }) else {
            return connections
        }
        return connections.filter { $0.id == serverId }
    }

    var body: some View {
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
        .background(
            SearchControllerBridge(query: $query, placeholder: Self.placeholder)
                .allowsHitTesting(false)
        )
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
            openProject(item.project.id, on: item.connection)
        } label: {
            ProjectListRow(
                project: item.project,
                subtitle: ProjectSubtitle.forOverview(item.overview),
                unreadCount: item.overview.unreadCount,
                isBusy: item.overview.isBusy
            )
        }
        .buttonStyle(.plain)
        .tint(.primary)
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

    /// 打开项目落点话题并推入聊天页（落点、自动新建与只读回退由共享引擎会话处理）
    private func openProject(_ projectId: String, on connection: ServerConnection<ConversationModels>) {
        Task { @MainActor in
            guard let threadId = await connection.session.openProjectThread(for: projectId) else { return }
            onSelectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
        }
    }
}

/// 搜索 Tab 原生搜索栏桥接：UISearchTab 要求搜索控制器挂在宿主导航项的 searchController 上
private struct SearchControllerBridge: UIViewControllerRepresentable {
    @Binding var query: String
    let placeholder: String

    func makeUIViewController(context: Context) -> SearchControllerHost {
        SearchControllerHost()
    }

    func updateUIViewController(_ controller: SearchControllerHost, context: Context) {
        controller.sync(query: $query, placeholder: placeholder)
    }
}

@MainActor
private final class SearchControllerHost: UIViewController, UISearchResultsUpdating, UISearchControllerDelegate {
    private var searchController: UISearchController?
    private var query: Binding<String>?
    private var placeholder = ""

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        attachIfNeeded()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        attachIfNeeded()
    }

    func sync(query: Binding<String>, placeholder: String) {
        self.query = query
        self.placeholder = placeholder
        attachIfNeeded()
    }

    /// 首次挂载时创建搜索控制器并挂到宿主导航项（不重复替换）
    private func attachIfNeeded() {
        guard let parent else { return }
        let controller: UISearchController
        if let existing = searchController {
            controller = existing
        } else {
            controller = UISearchController(searchResultsController: nil)
            controller.searchResultsUpdater = self
            controller.delegate = self
            controller.obscuresBackgroundDuringPresentation = false
            controller.searchBar.autocapitalizationType = .none
            controller.searchBar.autocorrectionType = .no
            searchController = controller
        }
        if controller.searchBar.placeholder != placeholder {
            controller.searchBar.placeholder = placeholder
        }
        let currentQuery = query?.wrappedValue ?? ""
        if controller.searchBar.text != currentQuery {
            controller.searchBar.text = currentQuery
        }
        let navItem = parent.navigationItem
        if navItem.searchController !== controller {
            navItem.searchController = controller
            navItem.hidesSearchBarWhenScrolling = false
        }
    }

    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard query?.wrappedValue != text else { return }
        query?.wrappedValue = text
    }

    func didDismissSearchController(_ searchController: UISearchController) {
        guard query?.wrappedValue.isEmpty == false else { return }
        query?.wrappedValue = ""
    }
}
