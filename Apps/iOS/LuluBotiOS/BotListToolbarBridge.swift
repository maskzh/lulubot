import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页导航栏与底部工具栏桥接：右上角为连接状态按钮（点击进设置）与「新建 Bot」按钮，底部工具栏为系统集成搜索按钮；
/// 新建菜单用 deferred 构建避免被 SwiftUI 刷新打断，搜索框输入实时回写到 SwiftUI 查询状态
struct BotListToolbarBridge: UIViewControllerRepresentable {
    let serverIcon: ServerIcon
    let status: ServerConnectionStatus
    let showsCreate: Bool
    let canCreate: Bool
    let onOpenSettings: () -> Void
    let createMenu: @MainActor () -> MenuModel
    @Binding var query: String

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(
            serverIcon: serverIcon,
            status: status,
            showsCreate: showsCreate,
            canCreate: canCreate,
            onOpenSettings: onOpenSettings,
            createMenu: createMenu,
            query: $query
        )
    }

    @MainActor
    final class Controller: UIViewController, UISearchResultsUpdating, UISearchControllerDelegate {
        private var serverIcon: ServerIcon = .server
        private var status: ServerConnectionStatus = .connecting
        private var showsCreate = true
        private var canCreate = false
        private var onOpenSettings: () -> Void = {}
        private var createMenu: @MainActor () -> MenuModel = { MenuModel(elements: []) }
        private var query: Binding<String>?
        private var statusHost: UIHostingController<AnyView>?
        private var statusItem: UIBarButtonItem?
        private var lastShownStatus: ServerConnectionStatus?
        private var lastShownIcon: ServerIcon?
        private var searchController: UISearchController?
        private var searchItem: UIBarButtonItem?
        private var createItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyToolbarIfAttached()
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
            onOpenSettings: @escaping () -> Void,
            createMenu: @escaping @MainActor () -> MenuModel,
            query: Binding<String>
        ) {
            self.serverIcon = serverIcon
            self.status = status
            self.showsCreate = showsCreate
            self.canCreate = canCreate
            self.onOpenSettings = onOpenSettings
            self.createMenu = createMenu
            self.query = query
            applyToolbarIfAttached()
        }

        /// 组装首页按钮：「+」与服务器按钮作为导航栏右上角系统合并按钮组（数组首项在最右、依次向左），搜索按钮放底部工具栏
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            let statusItem = makeStatusItem()
            let create = makeCreateItem()

            var rightItems: [UIBarButtonItem] = [statusItem]
            if let create {
                rightItems.append(create)
            }
            let currentRight = parent.navigationItem.rightBarButtonItems ?? []
            if currentRight.count != rightItems.count || zip(currentRight, rightItems).contains(where: { $0 !== $1 }) {
                parent.navigationItem.rightBarButtonItems = rightItems
            }

            let search = makeSearchItem(in: parent)
            let items: [UIBarButtonItem] = search.map { [UIBarButtonItem(systemItem: .flexibleSpace), $0] } ?? []
            let current = parent.toolbarItems ?? []
            if current.count != items.count || zip(current, items).contains(where: { $0 !== $1 }) {
                parent.toolbarItems = items
            }
        }

        /// 连接状态按钮（右上角，右起第一项）
        private func makeStatusItem() -> UIBarButtonItem {
            if statusHost == nil {
                let host = UIHostingController(rootView: makeStatusView())
                host.sizingOptions = [.intrinsicContentSize]
                host.view.backgroundColor = .clear
                statusHost = host
                statusItem = UIBarButtonItem(customView: host.view)
                lastShownStatus = status
                lastShownIcon = serverIcon
            } else if lastShownStatus != status || lastShownIcon != serverIcon {
                lastShownStatus = status
                lastShownIcon = serverIcon
                statusHost?.rootView = makeStatusView()
            }
            return statusItem ?? UIBarButtonItem()
        }

        private func makeStatusView() -> AnyView {
            AnyView(
                ServerIconStatusButton(
                    icon: serverIcon,
                    status: status,
                    onOpenSettings: { [weak self] in self?.onOpenSettings() }
                )
            )
        }

        /// 系统集成搜索按钮（iOS 26 底部工具栏集成搜索，未激活时为搜索按钮）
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
            }
            if searchItem == nil {
                let item = navItem.searchBarPlacementBarButtonItem
                item.accessibilityLabel = L("搜索", "Search")
                searchItem = item
            }
            return searchItem
        }

        /// 「新建 Bot」按钮（右上角，位于服务器按钮左侧，菜单延迟构建）
        private func makeCreateItem() -> UIBarButtonItem? {
            guard showsCreate else {
                createItem = nil
                return nil
            }
            if createItem == nil {
                let item = UIBarButtonItem(
                    image: UIImage(systemName: "plus"),
                    menu: UIMenu(children: [
                        UIDeferredMenuElement.uncached { [weak self] completion in
                            let build: @MainActor () -> [UIMenuElement] = {
                                guard let self else { return [] }
                                return NativeMenuBuilder.uiMenu(self.createMenu()).children
                            }
                            if Thread.isMainThread {
                                MainActor.assumeIsolated { completion(build()) }
                            } else {
                                DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                            }
                        }
                    ])
                )
                item.accessibilityLabel = L("新建 Bot", "New Bot")
                createItem = item
            }
            createItem?.isEnabled = canCreate
            return createItem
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
