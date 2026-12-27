import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 生成内容页原生控制器：与聊天页一致的全屏滚动框架（内容延伸到导航栏下方，由系统 scroll edge effect 虚化），
/// 顶栏展示导航标题与右侧类型筛选原生玻璃按钮（展开下拉菜单），搜索集成在底部工具栏并原地展开
@MainActor
final class GeneratedContentViewController: UIViewController {
    /// 顶栏筛选按钮图标（与系统「照片」App 筛选按钮同款）
    private static let filterSymbolName = "line.3.horizontal.decrease"

    private let model: GeneratedContentModel
    private let onOpenSettings: () -> Void
    private var dynamicTypeSize: DynamicTypeSize
    private let remoteFiles: RemoteFiles
    private var contentHost: UIHostingController<AnyView>!
    private var searchController: UISearchController!

    init(
        state: MobileState,
        filter: GeneratedContentBotFilter?,
        dynamicTypeSize: DynamicTypeSize,
        remoteFiles: RemoteFiles,
        onOpenSettings: @escaping () -> Void
    ) {
        self.model = GeneratedContentModel(pool: state.pool, filter: filter)
        self.onOpenSettings = onOpenSettings
        self.dynamicTypeSize = dynamicTypeSize
        self.remoteFiles = remoteFiles
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor
        setupContent()
        setupNavigationBar()
    }

    /// 系统动态字号变化：重建内容宿主
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        guard isViewLoaded else { return }
        contentHost.rootView = makeContentRootView()
    }

    // MARK: - 子视图搭建

    private func setupContent() {
        contentHost = UIHostingController(rootView: makeContentRootView())
        contentHost.view.backgroundColor = .clear
        contentHost.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(contentHost)
        view.addSubview(contentHost.view)
        // 与聊天页一致：内容视图铺满整页（含导航栏下方），滚动内容由系统导航栏提供顶部虚化
        NSLayoutConstraint.activate([
            contentHost.view.topAnchor.constraint(equalTo: view.topAnchor),
            contentHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            contentHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            contentHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        contentHost.didMove(toParent: self)
    }

    private func setupNavigationBar() {
        let searchController = UISearchController(searchResultsController: nil)
        searchController.searchResultsUpdater = self
        searchController.delegate = self
        searchController.obscuresBackgroundDuringPresentation = false
        searchController.searchBar.placeholder = L("搜索标题、描述", "Search title, description")
        searchController.searchBar.autocapitalizationType = .none
        searchController.searchBar.autocorrectionType = .no
        self.searchController = searchController

        // iOS 26 原生集成搜索：集成到底部工具栏，点击后在底部原地展开搜索框
        navigationItem.searchController = searchController
        navigationItem.preferredSearchBarPlacement = .integrated
        let searchItem = navigationItem.searchBarPlacementBarButtonItem
        searchItem.accessibilityLabel = L("搜索", "Search")
        toolbarItems = [searchItem]

        // 导航标题：Bot 内页显示「{Bot 名} 的生成内容」，跨 Bot 汇总页显示「生成内容」
        if let botName = model.filter?.botName {
            navigationItem.title = L("\(botName) 的生成内容", "\(botName)'s Generated Content")
        } else {
            navigationItem.title = L("生成内容", "Generated Content")
        }
        // 与首页一致：标题居中（iOS 27 二级页面默认可能左对齐）
        if #available(iOS 27.2, *) {
            navigationItem.titleAlignment = .center
        }
        navigationItem.rightBarButtonItems = [makeFilterItem()]
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 底部工具栏承载集成搜索，进入本页时显示
        navigationController?.setToolbarHidden(false, animated: animated)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 离开本页时隐藏工具栏，避免其他页面底部留出空栏
        navigationController?.setToolbarHidden(true, animated: animated)
    }

    /// 顶栏筛选按钮：使用系统 UIMenu，菜单延迟构建以拿到最新的选中项与数量
    private func makeFilterItem() -> UIBarButtonItem {
        let item = UIBarButtonItem(
            image: UIImage(systemName: Self.filterSymbolName),
            menu: UIMenu(children: [
                UIDeferredMenuElement.uncached { [weak self] completion in
                    let build: @MainActor () -> [UIMenuElement] = {
                        guard let self else { return [] }
                        return GeneratedContentKindFilter.allCases.map { option in
                            UIAction(
                                title: "\(option.title) \(self.model.count(for: option))",
                                image: UIImage(systemName: option.symbolName),
                                state: self.model.selectedKind == option ? .on : .off
                            ) { [weak self] _ in
                                self?.model.selectedKind = option
                            }
                        }
                    }
                    if Foundation.Thread.isMainThread {
                        MainActor.assumeIsolated { completion(build()) }
                    } else {
                        DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                    }
                }
            ])
        )
        item.accessibilityLabel = L("筛选", "Filter")
        return item
    }

    private func makeContentRootView() -> AnyView {
        AnyView(
            GeneratedContentView(model: model, onOpenSettings: onOpenSettings)
                .dynamicTypeSize(dynamicTypeSize)
                .environment(\.remoteFiles, remoteFiles)
        )
    }

}

extension GeneratedContentViewController: UISearchResultsUpdating {
    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        // 仅在文本实际变化时写入，避免搜索框刚展开时触发一次多余的整页重算
        guard model.searchText != text else { return }
        model.searchText = text
    }
}

extension GeneratedContentViewController: UISearchControllerDelegate {
    func didDismissSearchController(_ searchController: UISearchController) {
        guard !model.searchText.isEmpty else { return }
        model.searchText = ""
    }
}

