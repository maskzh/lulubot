import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 首页共享筛选状态：对话 / 项目 / 搜索三个 Tab 共用同一服务器筛选
@MainActor
@Observable
final class HomeFilterState {
    /// 所选服务器连接 id，nil 表示全部
    var selectedServerId: String?
}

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
    /// 项目分区是否显示最右侧「更多」按钮（对话分区不显示）
    let showsMore: Bool
    let moreMenu: @MainActor () -> MenuModel
    /// 是否显示顶栏服务器连接状态按钮（项目分区隐藏，仅保留「+」与筛选 / 更多）
    let showsServerStatus: Bool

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
            showsMore: showsMore,
            moreMenu: moreMenu,
            showsServerStatus: showsServerStatus
        )
    }

    @MainActor
    final class Controller: UIViewController {
        /// 顶栏筛选按钮图标（与生成内容页筛选按钮一致）
        private static let filterSymbolName = "line.3.horizontal.decrease"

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
        private var showsMore = false
        private var moreMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var showsServerStatus = true
        private var statusItem: UIBarButtonItem?
        private var lastShownStatus: ServerConnectionStatus?
        private var lastShownIcon: ServerIcon?
        private var createItem: UIBarButtonItem?
        /// 「+」按钮当前形态：true 为直接动作，false 为菜单，nil 为尚未创建
        private var lastCreateIsAction: Bool?
        private var filterItem: UIBarButtonItem?
        private var moreItem: UIBarButtonItem?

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
            createAction: (@MainActor () -> Void)?,
            createAccessibilityLabel: String,
            createMenu: @escaping @MainActor () -> MenuModel,
            filterMenu: @escaping @MainActor () -> MenuModel,
            showsMore: Bool,
            moreMenu: @escaping @MainActor () -> MenuModel,
            showsServerStatus: Bool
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
            self.showsMore = showsMore
            self.moreMenu = moreMenu
            self.showsServerStatus = showsServerStatus
            applyToolbarIfAttached()
        }

        /// 组装首页导航栏右侧按钮：视觉从左到右为「+」、服务器、筛选（服务器与筛选相邻同组）
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            let navItem = parent.navigationItem
            // rightBarButtonItems 第一个最靠右：视觉顺序为「+」、服务器、筛选（、更多，项目分区），服务器 / 筛选 / 更多相邻同组
            let rightItems = [makeMoreItem(), makeFilterItem(), showsServerStatus ? makeStatusItem() : nil, makeCreateItem()].compactMap { $0 }
            let currentRight = navItem.rightBarButtonItems ?? []
            if currentRight.count != rightItems.count || zip(currentRight, rightItems).contains(where: { $0 !== $1 }) {
                navItem.rightBarButtonItems = rightItems.isEmpty ? nil : rightItems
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
                        menu: deferredMenu { [weak self] in self?.createMenu() ?? MenuModel(elements: []) }
                    )
                }
                // 不与右侧按钮组共享玻璃背景，保持独立圆形按钮
                item.sharesBackground = false
                createItem = item
            }
            createItem?.accessibilityLabel = createAccessibilityLabel
            createItem?.isEnabled = canCreate
            return createItem
        }

        /// 「更多」按钮（项目分区最右侧，与服务器 / 筛选按钮共享同一玻璃背景；菜单延迟构建）
        private func makeMoreItem() -> UIBarButtonItem? {
            guard showsMore else {
                moreItem = nil
                return nil
            }
            if moreItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: "ellipsis"),
                    menu: deferredMenu { [weak self] in self?.moreMenu() ?? MenuModel(elements: []) }
                )
                item.accessibilityLabel = L("更多", "More")
                moreItem = item
            }
            return moreItem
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
    }
}
