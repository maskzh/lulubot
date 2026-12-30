import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 制品页原生控制器：作为首页「制品」Tab 根页，复用 `ArtifactsView` 渲染跨服务器制品网格，
/// 并唯一持有 `navigationItem` 右上角筛选按钮（类型筛选与多服服务器筛选合并）；
/// 根页规范（28pt 左对齐标题、字号刷新）由 `ConversationNavigationHost` 统一配置
@MainActor
final class ArtifactsViewController: UIHostingController<AnyView> {
    private let state: MobileState
    private let filter: HomeFilterState
    private let model: ArtifactModel<ConversationModels>
    private let onOpenSettings: () -> Void
    private var dynamicTypeSize: DynamicTypeSize
    private var filterItem: UIBarButtonItem?

    init(
        state: MobileState,
        filter: HomeFilterState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void
    ) {
        self.state = state
        self.filter = filter
        self.model = ArtifactModel(pool: state.pool, selectedServerId: filter.activeServerId(in: state.connections))
        self.onOpenSettings = onOpenSettings
        self.dynamicTypeSize = dynamicTypeSize
        super.init(rootView: AnyView(EmptyView()))
        rootView = makeRootView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        syncFilterToolbarItem()
    }

    /// 利用 iOS 26 UIKit Observation 自动跟踪连接列表、服务器筛选与类型筛选变化，幂等更新筛选按钮
    override func updateProperties() {
        super.updateProperties()
        syncFilterToolbarItem()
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

    /// 按连接与筛选状态同步右上角筛选按钮（有连接时显示，选中具体服务器或非「全部」类型时呈激活品牌色）
    private func syncFilterToolbarItem() {
        let connections = state.connections
        guard !connections.isEmpty else {
            filterItem = nil
            navigationItem.setRightBarButtonItemsIfChanged([])
            return
        }
        let activeServerId = filter.activeServerId(in: connections)
        let isActive = activeServerId != nil || model.selectedKind != .all
        if filterItem == nil {
            let item = UIBarButtonItem(
                image: UIImage(systemName: ToolbarFilterButtonStyle.symbolName),
                menu: makeDeferredToolbarMenu { [weak self] in
                    self?.toolbarFilterMenu() ?? MenuModel(elements: [])
                }
            )
            filterItem = item
        }
        filterItem?.setAccessibilityLabelIfChanged(L("筛选", "Filter"))
        filterItem?.setSelectedIfChanged(
            isActive,
            tint: isActive ? ToolbarFilterButtonStyle.activeTintColor : nil
        )
        navigationItem.setRightBarButtonItemsIfChanged(filterItem.map { [$0] } ?? [])
    }

    /// 筛选菜单：多服时先给服务器筛选分组，再给类型筛选分组（各档位带当前数量与选中对勾）
    private func toolbarFilterMenu() -> MenuModel {
        let connections = state.connections
        var elements: [MenuElement] = []
        if connections.count >= 2 {
            let selected = filter.activeServerId(in: connections)
            var serverElements: [MenuElement] = [
                .action(
                    title: L("全部", "All"),
                    icon: .systemImage(ServerIcon.cloud.symbolName),
                    isChecked: selected == nil
                ) { [weak self] in
                    self?.filter.selectedServerId = nil
                    self?.model.selectedServerId = nil
                }
            ]
            for connection in connections {
                serverElements.append(.action(
                    title: state.serverTitle(for: connection.id),
                    icon: .systemImage(state.icon(for: connection.address).symbolName),
                    isChecked: selected == connection.id
                ) { [weak self] in
                    self?.filter.selectedServerId = connection.id
                    self?.model.selectedServerId = connection.id
                })
            }
            elements.append(.group(title: L("服务器", "Server"), serverElements))
        }
        let kindElements = ArtifactKindFilter.allCases.map { option in
            MenuElement.action(
                title: "\(option.title) \(model.count(for: option))",
                icon: .systemImage(option.symbolName),
                isChecked: model.selectedKind == option
            ) { [weak self] in
                self?.model.selectedKind = option
            }
        }
        elements.append(.group(title: L("类型", "Type"), kindElements))
        return MenuModel(elements: elements)
    }
}
