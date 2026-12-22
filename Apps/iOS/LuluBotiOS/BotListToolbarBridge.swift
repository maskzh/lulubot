import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// iOS 首页底部工具栏桥接：只承载系统集成搜索按钮（服务器与新建 Bot 按钮已移到自定义顶部标题栏）；
/// 搜索框输入实时回写到 SwiftUI 查询状态
struct BotListToolbarBridge: UIViewControllerRepresentable {
    @Binding var query: String

    func makeUIViewController(context: Context) -> Controller {
        Controller()
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.sync(query: $query)
    }

    @MainActor
    final class Controller: UIViewController, UISearchResultsUpdating, UISearchControllerDelegate {
        private var query: Binding<String>?
        private var searchController: UISearchController?
        private var searchItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            applyToolbarIfAttached()
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            applyToolbarIfAttached()
        }

        func sync(query: Binding<String>) {
            self.query = query
            applyToolbarIfAttached()
        }

        /// 组装底部工具栏：搜索按钮靠右
        private func applyToolbarIfAttached() {
            guard let parent else { return }
            var items: [UIBarButtonItem] = []
            if let search = makeSearchItem(in: parent) {
                items.append(UIBarButtonItem(systemItem: .flexibleSpace))
                items.append(search)
            }
            let current = parent.toolbarItems ?? []
            if current.count != items.count || zip(current, items).contains(where: { $0 !== $1 }) {
                parent.toolbarItems = items
            }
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
