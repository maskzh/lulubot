import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页底部导航入口（对话 / 项目）
enum HomeTab: Int {
    /// 长期 Bot 对话列表
    case chats
    /// 项目列表
    case projects
}

/// iOS 首页导航栏与底部工具栏桥接：导航栏右侧为独立「新建」按钮与「服务器 + 筛选」按钮组（服务器在左、筛选在右），底部工具栏左侧为「对话 / 项目」双入口，右侧为搜索按钮（点击原地展开搜索框）；
/// 新建与筛选菜单用 deferred 构建避免被 SwiftUI 刷新打断，搜索框输入实时回写到 SwiftUI 查询状态
struct BotListToolbarBridge: UIViewControllerRepresentable {
    let serverIcon: ServerIcon
    let status: ServerConnectionStatus
    let showsCreate: Bool
    let canCreate: Bool
    let showsFilter: Bool
    /// 是否已按具体服务器筛选（非「全部」），用于筛选按钮激活色
    let isFilterActive: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel
    let filterMenu: @MainActor () -> MenuModel
    @Binding var query: String
    @Binding var selectedTab: HomeTab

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
            createMenu: createMenu,
            filterMenu: filterMenu,
            query: $query,
            selectedTab: $selectedTab
        )
    }

    @MainActor
    final class Controller: UIViewController, UISearchResultsUpdating, UISearchControllerDelegate {
        /// 顶栏筛选按钮图标（与生成内容页筛选按钮一致）
        private static let filterSymbolName = "line.3.horizontal.decrease"

        private var serverIcon: ServerIcon = .cloud
        private var status: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var showsFilter = false
        private var isFilterActive = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var filterMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var query: Binding<String>?
        private var selectedTab: Binding<HomeTab>?
        private var statusItem: UIBarButtonItem?
        private var lastShownStatus: ServerConnectionStatus?
        private var lastShownIcon: ServerIcon?
        private var searchController: UISearchController?
        private var searchItem: UIBarButtonItem?
        private var createItem: UIBarButtonItem?
        private var filterItem: UIBarButtonItem?
        /// 底部工具栏「对话 / 项目」双入口分段控件
        private var tabSegment: UISegmentedControl?
        private var tabItem: UIBarButtonItem?
        /// 底部工具栏弹性占位：把搜索按钮推到最右侧
        private let toolbarSpacer = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyToolbarIfAttached()
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Controller, _) in
                self.refreshStatusIcon()
            }
        }

        /// 按当前外观渲染服务器按钮图标
        private func statusImage() -> UIImage {
            ServerStatusBarIcon.image(icon: serverIcon, status: status, style: traitCollection.userInterfaceStyle)
        }

        /// 深浅色切换后按当前外观重绘服务器图标
        private func refreshStatusIcon() {
            guard statusItem != nil else { return }
            statusItem?.image = statusImage()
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
            createMenu: @escaping @MainActor () -> MenuModel,
            filterMenu: @escaping @MainActor () -> MenuModel,
            query: Binding<String>,
            selectedTab: Binding<HomeTab>
        ) {
            self.serverIcon = serverIcon
            self.status = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.showsFilter = showsFilter
            self.isFilterActive = isFilterActive
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            self.filterMenu = filterMenu
            self.query = query
            self.selectedTab = selectedTab
            syncTabSegment()
            applyToolbarIfAttached()
        }

        /// 同步底部双入口的选中态与搜索框占位文案
        private func syncTabSegment() {
            let tab = selectedTab?.wrappedValue ?? .chats
            if tabSegment?.selectedSegmentIndex != tab.rawValue {
                tabSegment?.selectedSegmentIndex = tab.rawValue
            }
            let placeholder = tab == .chats ? L("搜索会话", "Search Conversations") : L("搜索项目", "Search Projects")
            if searchController?.searchBar.placeholder != placeholder {
                searchController?.searchBar.placeholder = placeholder
            }
        }

        /// 组装首页按钮：导航栏右侧从左到右为「+」独立按钮、「服务器 + 筛选」按钮组，底部工具栏右侧为搜索按钮
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            let navItem = parent.navigationItem
            if !(navItem.leftBarButtonItems ?? []).isEmpty {
                navItem.leftBarButtonItems = nil
            }
            // rightBarButtonItems 第一个最靠右：视觉顺序为「+」、服务器、筛选（服务器与筛选相邻同组）
            let rightItems = [makeFilterItem(), makeStatusItem(), makeCreateItem()].compactMap { $0 }
            let currentRight = navItem.rightBarButtonItems ?? []
            if currentRight.count != rightItems.count || zip(currentRight, rightItems).contains(where: { $0 !== $1 }) {
                navItem.rightBarButtonItems = rightItems.isEmpty ? nil : rightItems
            }

            let items = [makeTabItem(), toolbarSpacer, makeSearchItem(in: parent)].compactMap { $0 }
            let current = parent.toolbarItems ?? []
            if current.count != items.count || zip(current, items).contains(where: { $0 !== $1 }) {
                parent.toolbarItems = items
            }
        }

        /// 连接状态按钮（顶栏右侧「服务器 + 筛选」按钮组的左位）：标准 UIBarButtonItem，图标与角标渲染成图片
        private func makeStatusItem() -> UIBarButtonItem {
            if statusItem == nil {
                let item = UIBarButtonItem(
                    image: statusImage(),
                    primaryAction: UIAction { [weak self] _ in self?.onOpenSettings() }
                )
                statusItem = item
                lastShownStatus = status
                lastShownIcon = serverIcon
            } else if lastShownStatus != status || lastShownIcon != serverIcon {
                lastShownStatus = status
                lastShownIcon = serverIcon
                statusItem?.image = statusImage()
            }
            statusItem?.accessibilityLabel = "\(serverIcon.label)，\(status.title)"
            statusItem?.accessibilityHint = L("打开服务端", "Open Servers")
            return statusItem ?? UIBarButtonItem()
        }

        /// 底部「对话 / 项目」双入口（原生分段控件，保持系统外观，不使用品牌色）
        private func makeTabItem() -> UIBarButtonItem? {
            if tabItem == nil {
                let segment = UISegmentedControl(items: [L("对话", "Chats"), L("项目", "Projects")])
                segment.selectedSegmentIndex = selectedTab?.wrappedValue.rawValue ?? 0
                segment.addAction(UIAction { [weak self] _ in
                    guard let self, let segment = self.tabSegment else { return }
                    self.selectedTab?.wrappedValue = HomeTab(rawValue: segment.selectedSegmentIndex) ?? .chats
                }, for: .valueChanged)
                segment.setContentHuggingPriority(.required, for: .horizontal)
                segment.accessibilityLabel = L("首页入口", "Home Sections")
                let item = UIBarButtonItem(customView: segment)
                tabSegment = segment
                tabItem = item
            }
            return tabItem
        }

        /// 系统集成搜索按钮（iOS 26 底部工具栏集成搜索，平时展示搜索按钮，点击原地展开搜索框）
        private func makeSearchItem(in parent: UIViewController) -> UIBarButtonItem? {
            if searchController == nil {
                let controller = UISearchController(searchResultsController: nil)
                controller.searchResultsUpdater = self
                controller.delegate = self
                controller.obscuresBackgroundDuringPresentation = false
                controller.searchBar.placeholder = L("搜索会话", "Search Conversations")
                controller.searchBar.autocapitalizationType = .none
                controller.searchBar.autocorrectionType = .no
                searchController = controller
            }
            guard let searchController else { return nil }
            let navItem = parent.navigationItem
            if navItem.searchController !== searchController {
                navItem.searchController = searchController
                navItem.preferredSearchBarPlacement = .integratedButton
                navItem.hidesSearchBarWhenScrolling = false
            }
            if searchItem == nil {
                let item = navItem.searchBarPlacementBarButtonItem
                item.accessibilityLabel = L("搜索", "Search")
                // 保持独立圆形玻璃按钮
                item.sharesBackground = false
                searchItem = item
            }
            return searchItem
        }

        /// 「新建 Bot」独立按钮（顶栏右侧，位于「服务器 + 筛选」按钮组左侧，菜单延迟构建）
        private func makeCreateItem() -> UIBarButtonItem? {
            guard showsCreate else {
                createItem = nil
                return nil
            }
            if createItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: "plus"),
                    menu: deferredMenu { [weak self] in self?.createMenu() ?? MenuModel(elements: []) }
                )
                item.accessibilityLabel = L("新建", "New")
                // 不与右侧按钮组共享玻璃背景，保持独立圆形按钮
                item.sharesBackground = false
                createItem = item
            }
            createItem?.isEnabled = canCreate
            return createItem
        }

        /// 服务器筛选按钮（顶栏右侧「服务器 + 筛选」按钮组的右位，仅多服显示；菜单延迟构建；选中具体服务器时系统激活态 + 品牌色）
        private func makeFilterItem() -> UIBarButtonItem? {
            guard showsFilter else {
                filterItem = nil
                return nil
            }
            if filterItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: Self.filterSymbolName),
                    menu: deferredMenu { [weak self] in self?.filterMenu() ?? MenuModel(elements: []) }
                )
                item.accessibilityLabel = L("筛选", "Filter")
                filterItem = item
            }
            filterItem?.isSelected = isFilterActive
            filterItem?.tintColor = isFilterActive ? UIColor(BrandTheme.accent) : nil
            return filterItem
        }

        /// 菜单每次展开前才构建，拿到 SwiftUI 侧最新状态
        private func deferredMenu(_ model: @escaping @MainActor () -> MenuModel) -> UIMenu {
            UIMenu(children: [
                UIDeferredMenuElement.uncached { completion in
                    let build: @MainActor () -> [UIMenuElement] = {
                        NativeMenuBuilder.uiMenu(model()).children
                    }
                    if Foundation.Thread.isMainThread {
                        MainActor.assumeIsolated { completion(build()) }
                    } else {
                        DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                    }
                }
            ])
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
}
