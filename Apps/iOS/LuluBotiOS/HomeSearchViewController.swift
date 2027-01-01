import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 搜索 Tab 根页：复用 `HomeSearchView` 渲染全局搜索结果，并唯一持有系统搜索框与右上角多服筛选按钮；
/// 根页规范（28pt 左对齐标题、字号刷新）由 `ConversationNavigationHost` 统一配置
@MainActor
final class HomeSearchViewController: UIHostingController<AnyView> {
    /// 结果行点按后的去向（由导航容器实现推入 / 定位 / 预览）
    struct Actions {
        let onSelectConversation: (ConversationRef) -> Void
        let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
        let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
        let onOpenArtifact: (ArtifactEntry<ConversationModels>) -> Void
    }

    private let state: MobileState
    private let filter: HomeFilterState
    private let search: HomeSearchModel<ConversationModels>
    private let actions: Actions
    private var dynamicTypeSize: DynamicTypeSize
    private let searchController = UISearchController(searchResultsController: nil)
    private lazy var filterItem = UIBarButtonItem(
        image: UIImage(systemName: ToolbarFilterButtonStyle.symbolName),
        menu: makeDeferredToolbarMenu { [weak self] in
            self?.filterMenu() ?? MenuModel(elements: [])
        }
    )

    init(
        state: MobileState,
        filter: HomeFilterState,
        search: HomeSearchModel<ConversationModels>,
        dynamicTypeSize: DynamicTypeSize,
        actions: Actions
    ) {
        self.state = state
        self.filter = filter
        self.search = search
        self.actions = actions
        self.dynamicTypeSize = dynamicTypeSize
        super.init(rootView: AnyView(EmptyView()))
        rootView = makeRootView()
        configureSearchController()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        syncFilterItem()
    }

    /// 利用 iOS 26 UIKit Observation 自动跟踪连接列表与服务器筛选变化，幂等更新筛选按钮
    override func updateProperties() {
        super.updateProperties()
        syncFilterItem()
    }

    /// 系统动态字号变化：显式重建根页 SwiftUI 视图
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        rootView = makeRootView()
    }

    private func makeRootView() -> AnyView {
        AnyView(
            HomeSearchView(
                state: state,
                filter: filter,
                search: search,
                onSelectConversation: actions.onSelectConversation,
                onLocateMessage: actions.onLocateMessage,
                onOpenProject: actions.onOpenProject,
                onOpenArtifact: actions.onOpenArtifact
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 在初始化阶段就把搜索框挂到导航项，保证首次点独立搜索按钮即可激活
    private func configureSearchController() {
        searchController.searchResultsUpdater = self
        searchController.delegate = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.autocapitalizationType = .none
        searchController.searchBar.autocorrectionType = .no
        searchController.searchBar.placeholder = HomeSearchView.placeholder
        searchController.searchBar.text = search.query
        navigationItem.searchController = searchController
        navigationItem.hidesSearchBarWhenScrolling = false
    }

    /// 多服时显示筛选按钮（选中具体服务器时呈激活品牌色），单服时不显示
    private func syncFilterItem() {
        let connections = state.connections
        guard connections.count >= 2 else {
            navigationItem.setRightBarButtonItemsIfChanged([])
            return
        }
        let activeServerId = filter.activeServerId(in: connections)
        let isFiltered = activeServerId != nil
        let label = activeServerId.map {
            L("已筛选：\(state.serverTitle(for: $0))", "Filtered: \(state.serverTitle(for: $0))")
        } ?? L("筛选服务端", "Filter Server")
        filterItem.setSelectedIfChanged(isFiltered, tint: isFiltered ? ToolbarFilterButtonStyle.activeTintColor : nil)
        filterItem.setAccessibilityLabelIfChanged(label)
        navigationItem.setRightBarButtonItemsIfChanged([filterItem])
    }

    /// 多服筛选菜单（与对话 / 项目 / 制品共享 `filter` 与 `ListMoreMenu.serverFilterMenu`）
    private func filterMenu() -> MenuModel {
        let servers = state.connections.map { connection in
            ServerFilterMenuItem(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                symbolName: state.icon(for: connection.address).symbolName
            )
        }
        return ListMoreMenu.serverFilterMenu(
            servers: servers,
            selectedServerId: filter.activeServerId(in: state.connections),
            onSelectServer: { [weak self] in self?.filter.selectedServerId = $0 }
        )
    }
}

extension HomeSearchViewController: UISearchResultsUpdating, UISearchControllerDelegate {
    /// 搜索框文字变化同步到共享查询状态
    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard search.query != text else { return }
        search.query = text
    }

    /// 取消搜索时清空查询词，回到未搜索的空态
    func didDismissSearchController(_ searchController: UISearchController) {
        guard !search.query.isEmpty else { return }
        search.query = ""
    }
}
