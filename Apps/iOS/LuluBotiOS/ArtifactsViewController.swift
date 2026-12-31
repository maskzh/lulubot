import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 制品页原生控制器：作为首页「制品」Tab 根页，复用 `ArtifactsView` 渲染跨服务器制品网格，
/// 并唯一持有 `navigationItem` 右上角「搜索 + 更多」按钮组（更多收口排序方式、类型筛选与多服服务器筛选）；
/// 根页规范（28pt 左对齐标题、字号刷新）由 `ConversationNavigationHost` 统一配置
@MainActor
final class ArtifactsViewController: UIHostingController<AnyView> {
    private let state: MobileState
    private let filter: HomeFilterState
    private let model: ArtifactModel<ConversationModels>
    private let onOpenSettings: () -> Void
    private let onOpenSearch: () -> Void
    private var dynamicTypeSize: DynamicTypeSize
    private var moreItem: UIBarButtonItem?
    private lazy var searchItem = makeHomeSearchBarItem { [weak self] in self?.onOpenSearch() }

    init(
        state: MobileState,
        filter: HomeFilterState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void,
        onOpenSearch: @escaping () -> Void
    ) {
        self.state = state
        self.filter = filter
        self.model = ArtifactModel(
            pool: state.pool,
            selectedServerId: filter.activeServerId(in: state.connections),
            sortOrder: state.clientPreferences.artifactSortOrder
        )
        self.onOpenSettings = onOpenSettings
        self.onOpenSearch = onOpenSearch
        self.dynamicTypeSize = dynamicTypeSize
        super.init(rootView: AnyView(EmptyView()))
        rootView = makeRootView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        syncToolbarItems()
    }

    /// 利用 iOS 26 UIKit Observation 自动跟踪连接列表、服务器筛选、类型筛选与排序变化，幂等更新顶栏按钮
    override func updateProperties() {
        super.updateProperties()
        model.sortOrder = state.clientPreferences.artifactSortOrder
        syncToolbarItems()
    }

    /// 系统动态字号变化：显式重建根页 SwiftUI 视图
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        rootView = makeRootView()
    }

    private func makeRootView() -> AnyView {
        AnyView(
            ArtifactsView(
                state: state,
                filter: filter,
                model: model,
                onOpenSettings: onOpenSettings
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 按连接与筛选状态同步右上角「搜索 + 更多」按钮组（有连接时显示，选中具体服务器或非「全部」类型时「更多」呈激活品牌色）
    private func syncToolbarItems() {
        let connections = state.connections
        guard !connections.isEmpty else {
            moreItem = nil
            navigationItem.setRightBarButtonItemsIfChanged([])
            return
        }
        let activeServerId = filter.activeServerId(in: connections)
        let isActive = activeServerId != nil || model.selectedKind != .all
        if moreItem == nil {
            let item = UIBarButtonItem(
                image: UIImage(systemName: ListMoreMenu.symbolName),
                menu: makeDeferredToolbarMenu { [weak self] in
                    self?.toolbarMoreMenu() ?? MenuModel(elements: [])
                }
            )
            moreItem = item
        }
        moreItem?.setAccessibilityLabelIfChanged(ListMoreMenu.buttonTitle)
        moreItem?.setSelectedIfChanged(
            isActive,
            tint: isActive ? ToolbarFilterButtonStyle.activeTintColor : nil
        )
        navigationItem.setRightBarButtonItemsIfChanged([moreItem, searchItem].compactMap { $0 })
    }

    /// 制品页「更多」菜单（排序、类型与多服筛选统一收口，与 Mac 共用 ArtifactMoreMenu）
    private func toolbarMoreMenu() -> MenuModel {
        let connections = state.connections
        let servers = connections.map { connection in
            ServerFilterMenuItem(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                symbolName: state.icon(for: connection.address).symbolName
            )
        }
        return ArtifactMoreMenu.model(
            selectedSort: state.clientPreferences.artifactSortOrder,
            onSelectSort: { [weak self] order in
                self?.state.setArtifactSortOrder(order)
                self?.model.sortOrder = order
            },
            selectedKind: model.selectedKind,
            countForKind: { [weak self] in self?.model.count(for: $0) ?? 0 },
            onSelectKind: { [weak self] option in
                self?.model.selectedKind = option
            },
            servers: servers,
            selectedServerId: filter.activeServerId(in: connections),
            onSelectServer: { [weak self] serverId in
                self?.filter.selectedServerId = serverId
                self?.model.selectedServerId = serverId
            }
        )
    }
}
