import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页导航栏桥接：右侧为「+」独立按钮与「服务器 + 筛选」按钮组（服务器在左、筛选在右）；菜单用 deferred 构建避免被 SwiftUI 刷新打断
struct BotListToolbarBridge: UIViewControllerRepresentable {
    let serverIcon: ServerIcon
    let status: ServerConnectionStatus
    let showsCreate: Bool
    let canCreate: Bool
    let showsFilter: Bool
    /// 是否已按具体服务器筛选（非「全部」），用于筛选按钮激活色
    let isFilterActive: Bool
    let onOpenSettings: () -> Void
    /// 「+」直接执行的动作（项目页单选服务器时为新建项目）；nil 表示展开菜单
    let createAction: (@MainActor () -> Void)?
    /// 「+」按钮的无障碍标签（对话页「新建 Bot」/ 项目页「新建项目」）
    let createAccessibilityLabel: String
    let createMenu: @MainActor () -> MenuModel
    let filterMenu: @MainActor () -> MenuModel
    /// 是否显示顶栏服务器连接状态按钮（项目分区隐藏，仅保留「+」、排序与筛选）
    let showsServerStatus: Bool
    /// 是否显示项目排序按钮（仅项目分区展示）
    let showsSort: Bool
    /// 项目排序菜单构建闭包
    let sortMenu: (@MainActor () -> MenuModel)?

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(
            serverIcon: serverIcon,
            status: status,
            showsCreate: showsCreate,
            canCreate: canCreate,
            showsFilter: showsFilter,
            isFilterActive: isFilterActive,
            onOpenSettings: onOpenSettings,
            createAction: createAction,
            createAccessibilityLabel: createAccessibilityLabel,
            createMenu: createMenu,
            filterMenu: filterMenu,
            showsServerStatus: showsServerStatus,
            showsSort: showsSort,
            sortMenu: sortMenu
        )
    }

    @MainActor
    final class Controller: UIViewController {
        /// 服务器状态图标当前已渲染的输入（图标、连接状态、深浅色外观）
        private struct StatusIconState: Equatable {
            let icon: ServerIcon
            let status: ServerConnectionStatus
            let style: UIUserInterfaceStyle
        }

        private var serverIcon: ServerIcon = .cloud
        private var status: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var showsFilter = false
        private var isFilterActive = false
        private var onOpenSettings: () -> Void = {}
        private var createAction: (@MainActor () -> Void)?
        private var createAccessibilityLabel = L("新建", "New")
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var filterMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var showsServerStatus = true
        private var showsSort = false
        private var sortMenu: (@MainActor () -> MenuModel)?
        private var statusItem: UIBarButtonItem?
        private var renderedStatusIcon: StatusIconState?
        private var createItem: UIBarButtonItem?
        /// 「+」按钮当前形态：true 为直接动作，false 为菜单，nil 为尚未创建
        private var lastCreateIsAction: Bool?
        private var sortItem: UIBarButtonItem?
        private var filterItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyToolbarIfAttached()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Controller, _) in
                self.refreshStatusIconIfNeeded()
            }
        }

        /// 按当前外观渲染服务器按钮图标
        private func statusImage(style: UIUserInterfaceStyle) -> UIImage {
            ServerStatusBarIcon.image(icon: serverIcon, status: status, style: style)
        }

        /// 当前应渲染的服务器状态图标输入
        private func currentStatusIconState() -> StatusIconState {
            StatusIconState(icon: serverIcon, status: status, style: traitCollection.userInterfaceStyle)
        }

        /// 仅在图标、连接状态或深浅色外观真正变化时重绘服务器按钮图标
        private func refreshStatusIconIfNeeded() {
            guard let statusItem else { return }
            let next = currentStatusIconState()
            guard renderedStatusIcon != next else { return }
            renderedStatusIcon = next
            statusItem.image = statusImage(style: next.style)
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyToolbarIfAttached()
        }

        func sync(
            serverIcon: ServerIcon,
            status: ServerConnectionStatus,
            showsCreate: Bool,
            canCreate: Bool,
            showsFilter: Bool,
            isFilterActive: Bool,
            onOpenSettings: @escaping () -> Void,
            createAction: (@MainActor () -> Void)?,
            createAccessibilityLabel: String,
            createMenu: @escaping @MainActor () -> MenuModel,
            filterMenu: @escaping @MainActor () -> MenuModel,
            showsServerStatus: Bool,
            showsSort: Bool,
            sortMenu: (@MainActor () -> MenuModel)?
        ) {
            self.serverIcon = serverIcon
            self.status = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.showsFilter = showsFilter
            self.isFilterActive = isFilterActive
            self.onOpenSettings = onOpenSettings
            self.createAction = createAction
            self.createAccessibilityLabel = createAccessibilityLabel
            self.createMenu = createMenu
            self.filterMenu = filterMenu
            self.showsServerStatus = showsServerStatus
            self.showsSort = showsSort
            self.sortMenu = sortMenu
            applyToolbarIfAttached()
        }

        /// 组装首页导航栏右侧按钮：视觉从左到右为「+」、服务器/排序、筛选（右侧工具相邻同组）
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            let navItem = parent.navigationItem
            // rightBarButtonItems 第一个最靠右：视觉顺序为「+」、服务器/排序、筛选
            let rightItems = [
                makeFilterItem(),
                showsServerStatus ? makeStatusItem() : nil,
                makeSortItem(),
                makeCreateItem(),
            ].compactMap { $0 }
            navItem.setRightBarButtonItemsIfChanged(rightItems)
        }

        /// 连接状态按钮（顶栏右侧「服务器 + 筛选」按钮组的左位）：标准 UIBarButtonItem，图标与角标渲染成图片
        private func makeStatusItem() -> UIBarButtonItem {
            let item: UIBarButtonItem
            if let existing = statusItem {
                item = existing
                refreshStatusIconIfNeeded()
            } else {
                let state = currentStatusIconState()
                item = UIBarButtonItem(
                    image: statusImage(style: state.style),
                    primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() }
                )
                statusItem = item
                renderedStatusIcon = state
            }
            item.setAccessibilityLabelIfChanged("\(serverIcon.label)，\(status.title)")
            item.setAccessibilityHintIfChanged(L("打开服务端", "Open Servers"))
            return item
        }

        /// 「+」独立按钮（顶栏右侧，位于「服务器 + 筛选」按钮组左侧）：直接动作与菜单两种形态按需重建
        private func makeCreateItem() -> UIBarButtonItem? {
            guard showsCreate else {
                createItem = nil
                lastCreateIsAction = nil
                return nil
            }
            let isAction = createAction != nil
            if createItem == nil || lastCreateIsAction != isAction {
                lastCreateIsAction = isAction
                let item: UIBarButtonItem
                if isAction {
                    item = UIBarButtonItem(
                        image: UIImage(systemName: "plus"),
                        primaryAction: UIAction { [weak self] _ in self?.createAction?() }
                    )
                } else {
                    item = UIBarButtonItem(
                        image: UIImage(systemName: "plus"),
                        menu: makeDeferredToolbarMenu { [weak self] in self?.createMenu() ?? MenuModel(elements: []) }
                    )
                }
                // 不与右侧按钮组共享玻璃背景，保持独立圆形按钮
                item.sharesBackground = false
                createItem = item
            }
            createItem?.setAccessibilityLabelIfChanged(createAccessibilityLabel)
            createItem?.setEnabledIfChanged(canCreate)
            return createItem
        }

        /// 项目排序按钮（仅项目分区显示；菜单延迟构建，中性原色）
        private func makeSortItem() -> UIBarButtonItem? {
            guard showsSort else {
                sortItem = nil
                return nil
            }
            if sortItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: ProjectSortMenu.symbolName),
                    menu: makeDeferredToolbarMenu { [weak self] in self?.sortMenu?() ?? MenuModel(elements: []) }
                )
                sortItem = item
            }
            sortItem?.setAccessibilityLabelIfChanged(ProjectSortMenu.buttonTitle)
            return sortItem
        }

        /// 服务器筛选按钮（顶栏右侧「服务器 + 筛选」按钮组的右位，仅多服显示；菜单延迟构建；选中具体服务器时系统激活态 + 品牌色）
        private func makeFilterItem() -> UIBarButtonItem? {
            guard showsFilter else {
                filterItem = nil
                return nil
            }
            if filterItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: ToolbarFilterButtonStyle.symbolName),
                    menu: makeDeferredToolbarMenu { [weak self] in self?.filterMenu() ?? MenuModel(elements: []) }
                )
                item.setAccessibilityLabelIfChanged(L("筛选", "Filter"))
                filterItem = item
            }
            filterItem?.setSelectedIfChanged(
                isFilterActive,
                tint: isFilterActive ? ToolbarFilterButtonStyle.activeTintColor : nil
            )
            return filterItem
        }
    }
}
