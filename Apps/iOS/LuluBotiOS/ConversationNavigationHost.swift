import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生导航容器：原生 `UITabBarController` 承接「对话 / 项目 / 制品 / 搜索」四个 Tab，每个 Tab 各自持有 `UINavigationController`
/// 完成原生推入动画与侧滑返回；并复用与 Mac 同构的 `ConversationMountPool` 在空闲时预挂载顶部会话的 `ChatViewController`
struct ConversationNavigationHost: UIViewControllerRepresentable {
    let state: MobileState
    /// 各连接会话列表与快照状态签名（驱动增删改排序会话时同步预热与缓存清理）
    let railSignature: String
    let dynamicTypeSize: DynamicTypeSize
    let onOpenSettings: () -> Void

    func makeUIViewController(context: Context) -> ConversationStackContainerController {
        ConversationStackContainerController(
            state: state,
            dynamicTypeSize: dynamicTypeSize,
            onOpenSettings: onOpenSettings
        )
    }

    func updateUIViewController(_ controller: ConversationStackContainerController, context: Context) {
        _ = railSignature
        controller.sync(
            state: state,
            dynamicTypeSize: dynamicTypeSize,
            onOpenSettings: onOpenSettings
        )
    }
}

/// 首页 Tab 稳定标识（同时用作 UITab identifier 与调试环境变量匹配键）
private enum HomeTabID: String {
    /// 对话 Tab
    case chats
    /// 项目 Tab
    case projects
    /// 制品 Tab
    case artifacts

    /// 该 Tab 顶栏搜索的范围
    var searchScope: HomeSearchScope {
        switch self {
        case .chats: .chats
        case .projects: .projects
        case .artifacts: .artifacts
        }
    }
}

/// Tab 图标栅格化使用的符号字号（与系统 Tab Bar 图标视觉大小一致）
private let homeTabIconPointSize: CGFloat = 24

/// 把 SF Symbol 栅格化成普通位图模板图：系统 Tab Bar 不再对其自动套用实心（fill）变体，从而保持镂空
private func homeTabRasterIcon(_ symbolName: String) -> UIImage? {
    let configuration = UIImage.SymbolConfiguration(pointSize: homeTabIconPointSize, weight: .regular)
    guard let symbol = UIImage(systemName: symbolName, withConfiguration: configuration) else { return nil }
    return UIGraphicsImageRenderer(size: symbol.size).image { _ in
        symbol.withTintColor(.black, renderingMode: .alwaysOriginal).draw(at: .zero)
    }.withRenderingMode(.alwaysTemplate)
}

/// 首页内容 Tab：纯图标不显示文字（名称只作为图标的无障碍标签）；未激活为镂空图标，激活时（iOS 26.1+ 的 `selectedImage`）换成对应实心图标
@MainActor
private func makeHomeContentTab(
    id: HomeTabID,
    title: String,
    symbol: String,
    navigationController nav: UINavigationController
) -> UITab {
    let image = homeTabRasterIcon(symbol)
    image?.accessibilityLabel = title
    let tab = UITab(title: "", image: image, identifier: id.rawValue) { _ in nav }
    if #available(iOS 26.1, *) {
        let selectedImage = homeTabRasterIcon("\(symbol).fill")
        selectedImage?.accessibilityLabel = title
        tab.selectedImage = selectedImage
    }
    return tab
}

/// 首页 Tab 登记项：导航栈、根页、Tab 与字号刷新回调统一登记，新增 Tab 只在这里追加
@MainActor
private struct HomeTabEntry {
    /// Tab 稳定标识（与 UITab identifier 一致）
    let id: HomeTabID
    /// 该 Tab 独立的导航栈
    let navigationController: UINavigationController
    /// Tab 根页控制器（SwiftUI host 或 UIKit VC）
    let rootController: UIViewController
    /// Tab 本体
    let tab: UITab
    /// 系统字号变化时刷新根页（SwiftUI host 重建 rootView；UIKit 根页调用自身的 updateDynamicTypeSize）
    let updateDynamicTypeSize: (DynamicTypeSize) -> Void
}

@MainActor
final class ConversationStackContainerController: UIViewController {
    /// 后台预挂载时等待 SwiftUI List / 图表完成首轮排版的停留时长
    private static let stagingLayoutSettleDelay: Duration = .milliseconds(60)
    /// 预挂载阶段临时占位容器的微弱不透明度（避免被 UIKit 当作完全隐藏而跳过布局）
    private static let stagingAlpha: CGFloat = 0.001
    /// 首页标题字号（对齐系统 Large Title 下一档 Title 1：28pt 加粗）
    private static let homeTitleFontSize: CGFloat = 28

    private var state: MobileState
    private var dynamicTypeSize: DynamicTypeSize
    private var onOpenSettings: () -> Void

    /// 与 Mac 主窗口共用的 LRU 会话保活池（键为 ConversationRef 复合 key）
    private var mountPool = ConversationMountPool()
    /// 按跨服会话引用缓存的已预热 `ChatViewController`
    private var cachedControllers: [ConversationRef: ChatViewController] = [:]
    /// 空闲预挂载任务
    private var prewarmTask: Task<Void, Never>?

    /// 隐藏在底层的预挂载宿主（独立于导航容器，避免后台预热干扰导航栈与键盘布局）
    private let stagingHost = UIViewController()
    private var stagingView: UIView { stagingHost.view }
    private let homeTabs = UITabBarController()
    /// 最近一次计算出的对话 / 项目未读总数（切换 Tab 时据此重算角标：激活的 Tab 不显示）
    private var chatsUnreadCount = 0
    private var projectsUnreadCount = 0
    /// 首页 Tab 注册表（顺序即底部 Tab Bar 顺序；导航栈遍历、选中识别与字号刷新都只读这里）
    private var tabEntries: [HomeTabEntry] = []
    /// 各 Tab 预建的原生搜索控制器（按 Tab 范围搜索；点顶栏搜索按钮时才挂到根页，底栏原地展开，收起后摘下）
    private var searchControllers: [HomeTabID: UISearchController] = [:]
    /// 所有 Tab 共用的服务器筛选状态
    private let filterState: HomeFilterState
    /// 首页搜索共享聚合模型（项目 / 制品 / 对话消息）
    private let searchModel: HomeSearchModel<ConversationModels>
    /// 调试构建：环境变量 LULUBOT_DEBUG_SEARCH_QUERY 指定初始搜索词（截图验收用）
    private static var debugInitialQuery: String {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SEARCH_QUERY"] ?? ""
        #else
        ""
        #endif
    }

    init(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void
    ) {
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenSettings = onOpenSettings
        let filter = HomeFilterState()
        self.filterState = filter
        self.searchModel = HomeSearchModel(pool: state.pool, filter: filter, initialQuery: Self.debugInitialQuery)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()

        stagingHost.view.frame = view.bounds
        stagingHost.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stagingHost.view.isUserInteractionEnabled = false
        stagingHost.view.alpha = Self.stagingAlpha
        stagingHost.view.isHidden = true
        addChild(stagingHost)
        view.insertSubview(stagingHost.view, at: 0)
        stagingHost.didMove(toParent: self)
        view.backgroundColor = DS.Surface.pageBackgroundUIColor

        setupTabs()
        startObservingTabBadges()
        startObservingNavigationRequest()
    }

    /// 搭建原生 Tab Bar：对话、项目、制品三个内容 Tab，全部登记进 Tab 注册表（搜索入口在各页顶栏）
    private func setupTabs() {
        let chats = registerHostingTab(
            id: .chats,
            rootTitle: L10n.appName,
            makeTab: { nav in
                makeHomeContentTab(
                    id: .chats,
                    title: L("对话", "Chats"),
                    symbol: "bubble.left.and.bubble.right",
                    navigationController: nav
                )
            },
            makeRoot: { [weak self] in self?.makeRootView(section: .chats) ?? AnyView(EmptyView()) }
        )
        let projects = registerHostingTab(
            id: .projects,
            rootTitle: L("项目", "Projects"),
            makeTab: { nav in
                makeHomeContentTab(
                    id: .projects,
                    title: L("项目", "Projects"),
                    symbol: "folder",
                    navigationController: nav
                )
            },
            makeRoot: { [weak self] in self?.makeRootView(section: .projects) ?? AnyView(EmptyView()) }
        )
        let artifacts = registerArtifactsTab()
        tabEntries = [chats, projects, artifacts]
        for entry in tabEntries {
            searchControllers[entry.id] = makeSearchController(scope: entry.id.searchScope)
        }
        homeTabs.tabs = tabEntries.map(\.tab)
        // 固定为底部 Tab Bar 模式，避免 iPad 上自动切换成侧栏
        homeTabs.mode = .tabBar
        homeTabs.tabBarMinimizeBehavior = .never
        // 激活态不用品牌色，用主文字色（浅色黑 / 深色白）区分
        homeTabs.tabBar.tintColor = .label
        homeTabs.delegate = self
        #if DEBUG
        switch ProcessInfo.processInfo.environment["LULUBOT_DEBUG_HOME_SECTION"] {
        case HomeTabID.projects.rawValue:
            homeTabs.selectedTab = projects.tab
        case HomeTabID.artifacts.rawValue:
            homeTabs.selectedTab = artifacts.tab
        default:
            break
        }
        #endif
        addChild(homeTabs)
        homeTabs.view.backgroundColor = DS.Surface.pageBackgroundUIColor
        homeTabs.view.frame = view.bounds
        homeTabs.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(homeTabs.view)
        homeTabs.didMove(toParent: self)
    }

    /// 登记一个 SwiftUI 根页 Tab：创建宿主与导航栈、配置首页导航栏与导航外观，并绑定字号刷新回调
    private func registerHostingTab(
        id: HomeTabID,
        rootTitle: String,
        makeTab: @escaping (UINavigationController) -> UITab,
        makeRoot: @escaping () -> AnyView
    ) -> HomeTabEntry {
        let host = UIHostingController(rootView: makeRoot())
        let nav = UINavigationController(rootViewController: host)
        configureHomeRoot(host, title: rootTitle, navigationBar: nav.navigationBar)
        nav.view.backgroundColor = DS.Surface.pageBackgroundUIColor
        nav.navigationBar.tintColor = .label
        nav.delegate = self
        return HomeTabEntry(
            id: id,
            navigationController: nav,
            rootController: host,
            tab: makeTab(nav),
            updateDynamicTypeSize: { [weak host] _ in
                host?.rootView = makeRoot()
            }
        )
    }

    /// 登记「制品」Tab：使用 UIKit 根页 `ArtifactsViewController`，字号变化时显式刷新其 SwiftUI 根视图
    private func registerArtifactsTab() -> HomeTabEntry {
        let controller = ArtifactsViewController(
            state: state,
            filter: filterState,
            dynamicTypeSize: dynamicTypeSize,
            onOpenSettings: onOpenSettings,
            onOpenSearch: { [weak self] in self?.openSearch() }
        )
        let nav = UINavigationController(rootViewController: controller)
        configureHomeRoot(controller, title: L("制品", "Artifacts"), navigationBar: nav.navigationBar)
        nav.view.backgroundColor = DS.Surface.pageBackgroundUIColor
        nav.navigationBar.tintColor = .label
        nav.delegate = self
        let tab = makeHomeContentTab(
            id: .artifacts,
            title: L("制品", "Artifacts"),
            symbol: "square.grid.2x2",
            navigationController: nav
        )
        return HomeTabEntry(
            id: .artifacts,
            navigationController: nav,
            rootController: controller,
            tab: tab,
            updateDynamicTypeSize: { [weak controller] size in
                controller?.updateDynamicTypeSize(size)
            }
        )
    }

    /// 按标识查找已登记的 Tab
    private func tabEntry(_ id: HomeTabID) -> HomeTabEntry? {
        tabEntries.first { $0.id == id }
    }

    /// 首页根页导航项：标题左对齐（browser 样式）、更大标题字号与图标返回
    private func configureHomeRoot(_ controller: UIViewController, title: String, navigationBar: UINavigationBar) {
        controller.navigationItem.title = title
        controller.navigationItem.largeTitleDisplayMode = .never
        controller.navigationItem.style = .browser
        applyHomeTitleFont(to: controller.navigationItem, navigationBar: navigationBar)
        controller.navigationItem.backButtonDisplayMode = .minimal
    }

    /// 顶栏搜索按钮：把当前 Tab 的搜索控制器挂到根页并激活，搜索框在底栏（键盘上方）展开，结果原地覆盖当前页（不推入新页面）
    private func openSearch() {
        let nav = activeNavigationController
        guard let entry = tabEntries.first(where: { $0.navigationController === nav }),
              let controller = searchControllers[entry.id],
              !controller.isActive else { return }
        let page = entry.rootController
        if page.navigationItem.searchController !== controller {
            page.navigationItem.preferredSearchBarPlacement = .integrated
            page.definesPresentationContext = true
            page.navigationItem.searchController = controller
            // 搜索框放进导航栈底部工具栏，由系统在激活时贴到键盘上方
            page.toolbarItems = [page.navigationItem.searchBarPlacementBarButtonItem]
        }
        nav.setToolbarHidden(false, animated: false)
        // 搜索期间隐藏 Tab Bar，避免收起键盘后底栏搜索框与 Tab Bar 重叠
        homeTabs.setTabBarHidden(true, animated: true)
        controller.isActive = true
    }

    /// 从根页摘下搜索控制器与底栏搜索框，页面与 Tab Bar 恢复原样
    private func detachSearch(_ controller: UISearchController) {
        for entry in tabEntries where entry.rootController.navigationItem.searchController === controller {
            entry.rootController.toolbarItems = nil
            entry.rootController.navigationItem.searchController = nil
            entry.navigationController.setToolbarHidden(true, animated: false)
        }
        homeTabs.setTabBarHidden(false, animated: true)
    }

    /// 某个 Tab 的搜索控制器：结果页复用 `HomeSearchView` 并限定范围，查询词与共享 `searchModel` 双向同步
    private func makeSearchController(scope: HomeSearchScope) -> UISearchController {
        let results = UIHostingController(rootView: makeSearchRootView(scope: scope))
        results.view.backgroundColor = DS.Surface.pageBackgroundUIColor
        let controller = UISearchController(searchResultsController: results)
        controller.searchResultsUpdater = self
        controller.delegate = self
        controller.obscuresBackgroundDuringPresentation = false
        // 搜索时保留顶栏标题与按钮，只在底栏展开搜索框
        controller.hidesNavigationBarDuringPresentation = false
        controller.searchBar.autocapitalizationType = .none
        controller.searchBar.autocorrectionType = .no
        controller.searchBar.placeholder = scope.placeholder
        return controller
    }

    /// 仅给首页导航项设置更大的标题字体（复制当前导航栏外观，避免影响二级页面）
    private func applyHomeTitleFont(to item: UINavigationItem, navigationBar: UINavigationBar) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: Self.homeTitleFontSize, weight: .bold),
            .foregroundColor: UIColor.label,
        ]
        /// 复制外观并替换标题字体，原外观为空时返回 nil 沿用默认
        func adjusted(_ base: UINavigationBarAppearance?) -> UINavigationBarAppearance? {
            guard let copied = base?.copy() as? UINavigationBarAppearance else { return nil }
            copied.titleTextAttributes = attributes
            return copied
        }
        item.standardAppearance = adjusted(navigationBar.standardAppearance)
        item.compactAppearance = adjusted(navigationBar.compactAppearance)
        item.scrollEdgeAppearance = adjusted(navigationBar.scrollEdgeAppearance)
    }

    /// 全部已登记 Tab 的导航栈（顺序与注册表一致）
    private var allNavigationControllers: [UINavigationController] {
        tabEntries.map(\.navigationController)
    }

    /// 当前选中 Tab 的导航栈：推入聊天页与弹出详情 Sheet 都落在当前 Tab 的导航控制器上
    private var activeNavigationController: UINavigationController {
        if let selected = homeTabs.selectedTab,
           let entry = tabEntries.first(where: { $0.tab === selected }) {
            return entry.navigationController
        }
        // 未选中任何 Tab 时回退到注册表首项（对话 Tab）
        return tabEntries[0].navigationController
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        syncStagingSafeAreaInsets()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncStagingSafeAreaInsets()
    }

    /// 推入页面后导航栏底部位置：导航栏尚未完成布局时按状态栏高度 + 导航栏标准高度估算
    private var pushedNavigationBarBottom: CGFloat {
        let bar = activeNavigationController.navigationBar
        let statusTop = view.safeAreaInsets.top
        if !bar.isHidden, bar.frame.maxY >= statusTop {
            return bar.frame.maxY
        }
        let barHeight = bar.sizeThatFits(CGSize(width: view.bounds.width, height: 0)).height
        return statusTop + barHeight
    }

    /// 同步预热宿主的安全区（顶部对齐导航栏底部、底部与左右对齐窗口安全区），避免后台预热在零安全区下算出失真的内边距与偏移
    private func syncStagingSafeAreaInsets() {
        let navBottom = pushedNavigationBarBottom
        let target = UIEdgeInsets(
            top: max(0, navBottom - stagingHost.view.safeAreaInsets.top + stagingHost.additionalSafeAreaInsets.top),
            left: 0,
            bottom: 0,
            right: 0
        )
        if stagingHost.additionalSafeAreaInsets != target {
            stagingHost.additionalSafeAreaInsets = target
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        evictInactiveControllers()
    }

    func sync(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void
    ) {
        let typeSizeChanged = self.dynamicTypeSize != dynamicTypeSize
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenSettings = onOpenSettings
        applyTabBadges(
            chats: filterState.chatUnreadCount(in: state.connections),
            projects: filterState.projectUnreadCount(in: state.connections)
        )
        installDraftThreadCallbacks()
        for controller in searchControllers.values where controller.isActive
            && controller.searchBar.text != searchModel.query {
            controller.searchBar.text = searchModel.query
        }

        if typeSizeChanged {
            for entry in tabEntries {
                entry.updateDynamicTypeSize(dynamicTypeSize)
            }
            for (id, controller) in searchControllers {
                (controller.searchResultsController as? UIHostingController<AnyView>)?.rootView =
                    makeSearchRootView(scope: id.searchScope)
            }
            for vc in cachedControllers.values where isInNavigationStack(vc) {
                vc.updateDynamicTypeSize(dynamicTypeSize)
            }
            for nav in allNavigationControllers {
                for vc in nav.viewControllers.compactMap({ $0 as? ArtifactsViewController }) {
                    vc.updateDynamicTypeSize(dynamicTypeSize)
                }
                for vc in nav.viewControllers.compactMap({ $0 as? ProjectHomeHostingController }) {
                    vc.updateDynamicTypeSize(dynamicTypeSize)
                }
            }
            evictInactiveControllers()
        }

        // 若当前聊天页所属服务器已移除，关闭其模态页并退回根列表
        for nav in allNavigationControllers {
            if let chat = nav.viewControllers.compactMap({ $0 as? ChatViewController }).last,
               state.pool.connection(for: chat.serverId) == nil {
                if nav.presentedViewController != nil {
                    nav.dismiss(animated: false)
                }
                nav.popToRootViewController(animated: false)
            }
        }

        // 已删除 Bot / 会话的栈内聊天页先收模态页再退栈：保留其下页面（单聊回列表、项目会话回项目主页）
        for nav in allNavigationControllers {
            let staleChats = nav.viewControllers.compactMap { $0 as? ChatViewController }.filter { chat in
                guard let connection = state.pool.connection(for: chat.serverId),
                      connection.session.mirror.hasLoadedSnapshot else { return false }
                return connection.session.mirror.target(for: chat.conversationId) == nil
            }
            guard !staleChats.isEmpty else { continue }
            if let presented = nav.presentedViewController, !presented.isBeingDismissed {
                nav.dismiss(animated: false)
            }
            let remaining = nav.viewControllers.filter { vc in
                !staleChats.contains { $0 === vc }
            }
            nav.setViewControllers(remaining, animated: view.window != nil)
            syncVisibleConversation()
        }

        pruneStaleCachedControllers()

        if state.connections.contains(where: { $0.session.mirror.hasLoadedSnapshot }) {
            scheduleIdlePrewarmIfNeeded()
        }
    }

    /// 清理已删除会话或已移除服务器的栈外缓存控制器（sync 与返回列表时均调用，防止曾压栈的已删会话泄漏）
    private func pruneStaleCachedControllers() {
        let liveKeys = Set(allOpenRefs().map(\.compositeKey))
        _ = mountPool.prune(keeping: liveKeys)
        for (ref, vc) in cachedControllers where !liveKeys.contains(ref.compositeKey) && !isInNavigationStack(vc) {
            detachFromStaging(vc)
            cachedControllers.removeValue(forKey: ref)
        }
    }

    /// 推入指定跨服会话：命中预热池时直接复用已排版好的控制器，零重建开销；
    /// 传入 `jumpTarget` 时在会话打开后定位并闪烁该消息（搜索结果跳转）
    func pushConversation(_ ref: ConversationRef, jumpTarget: TranscriptJumpTarget? = nil, resetToRoot: Bool = false, animated: Bool = true) {
        guard let vc = dequeueController(for: ref) else { return }
        let nav = activeNavigationController
        detachFromOtherNavigationStackIfNeeded(vc, target: nav)
        let finishJump = { if let jumpTarget { vc.jump(to: jumpTarget) } }
        if resetToRoot {
            if nav.presentedViewController != nil {
                nav.dismiss(animated: false)
            }
            if nav.viewControllers.count == 2, nav.topViewController === vc {
                finishJump()
                return
            }
            if nav.viewControllers.contains(vc) {
                nav.popToViewController(vc, animated: animated)
                finishJump()
                return
            }
            if let root = nav.viewControllers.first {
                nav.setViewControllers([root, vc], animated: animated)
            }
            finishJump()
            return
        }
        if nav.topViewController === vc {
            finishJump()
            return
        }
        if nav.viewControllers.contains(vc) {
            nav.popToViewController(vc, animated: animated)
            finishJump()
            return
        }
        nav.pushViewController(vc, animated: animated)
        finishJump()
    }

    /// 推入项目主页（点项目列表行、搜索命中、归档项目与新建项目完成后的统一落点）
    func pushProjectHome(for connection: ServerConnection<ConversationModels>, projectId: String) {
        let nav = activeNavigationController
        if let top = nav.topViewController as? ProjectHomeHostingController,
           top.serverId == connection.id, top.projectId == projectId {
            return
        }
        if let existing = nav.viewControllers.last(where: {
            guard let page = $0 as? ProjectHomeHostingController else { return false }
            return page.serverId == connection.id && page.projectId == projectId
        }) {
            nav.popToViewController(existing, animated: true)
            return
        }
        nav.pushViewController(makeProjectHomeController(for: connection, projectId: projectId), animated: true)
    }

    /// 构造项目主页宿主控制器（列表跳转与深链规范三层栈共用）
    private func makeProjectHomeController(
        for connection: ServerConnection<ConversationModels>,
        projectId: String
    ) -> ProjectHomeHostingController {
        let headerModel = ProjectHomeHeaderModel()
        let page = ProjectHomePage(
            session: connection.session,
            projectId: projectId,
            models: connection.conversationModels,
            onOpenThread: { [weak self] thread in
                self?.pushConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
            },
            headerModel: headerModel
        )
        .dynamicTypeSize(dynamicTypeSize)
        .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = ProjectHomeHostingController(
            serverId: connection.id,
            projectId: projectId,
            session: connection.session,
            dynamicTypeSize: dynamicTypeSize,
            headerModel: headerModel,
            onNewThread: { [weak self] bot in
                self?.openProjectDraft(projectId: projectId, bot: bot, connection: connection)
            },
            rootView: AnyView(page)
        )
        vc.navigationItem.largeTitleDisplayMode = .never
        vc.navigationItem.backButtonDisplayMode = .minimal
        vc.hidesBottomBarWhenPushed = true
        return vc
    }

    /// 从项目列表长按直接开新会话：一步推入 `[根页, 项目主页, 草稿聊天页]`，返回落回项目主页
    func pushProjectDraft(for connection: ServerConnection<ConversationModels>, projectId: String, bot: Bot) {
        guard let draft = connection.session.beginProjectDraft(projectId: projectId, botId: bot.id) else { return }
        pushProjectConversation(for: connection, projectId: projectId, conversationId: draft.id)
    }

    /// 从项目列表项目信息页打开指定项目会话：保持 `[根页, 项目主页, 会话聊天页]` 三层导航栈
    func pushProjectConversation(
        for connection: ServerConnection<ConversationModels>,
        projectId: String,
        conversationId: String
    ) {
        let ref = ConversationRef(serverId: connection.id, conversationId: conversationId)
        guard let chatVC = dequeueController(for: ref) else { return }
        let nav = activeNavigationController
        detachFromOtherNavigationStackIfNeeded(chatVC, target: nav)
        let homeVC = makeProjectHomeController(for: connection, projectId: projectId)
        if let root = nav.viewControllers.first {
            nav.setViewControllers([root, homeVC, chatVC], animated: true)
        } else {
            nav.setViewControllers([homeVC, chatVC], animated: true)
        }
    }

    /// 为项目成员开启懒创建草稿话题并推入其聊天页（发出首条消息前不产生服务端话题）
    private func openProjectDraft(projectId: String, bot: Bot, connection: ServerConnection<ConversationModels>) {
        guard let draft = connection.session.beginProjectDraft(projectId: projectId, botId: bot.id) else { return }
        pushConversation(ConversationRef(serverId: connection.id, conversationId: draft.id))
    }

    /// 为各连接安装懒创建草稿转正回调：首条消息发出并创建真实话题后替换栈顶草稿聊天页
    private func installDraftThreadCallbacks() {
        for connection in state.connections {
            connection.session.onDraftThreadCreated = { [weak self, weak connection] draftId, thread in
                guard let self, let connection else { return }
                self.handleDraftThreadCreated(draftId: draftId, thread: thread, connection: connection)
            }
        }
    }

    private func handleDraftThreadCreated(
        draftId: String,
        thread: BotThread,
        connection: ServerConnection<ConversationModels>
    ) {
        let draftRef = ConversationRef(serverId: connection.id, conversationId: draftId)
        let realRef = ConversationRef(serverId: connection.id, conversationId: thread.id)
        for nav in allNavigationControllers {
            guard let index = nav.viewControllers.firstIndex(where: { ($0 as? ChatViewController)?.ref == draftRef }) else { continue }
            if index == nav.viewControllers.count - 1 {
                replaceTopConversation(with: realRef, in: nav)
            } else {
                guard let vc = dequeueController(for: realRef) else { return }
                detachFromOtherNavigationStackIfNeeded(vc, target: nav)
                var stack = nav.viewControllers
                stack[index] = vc
                nav.setViewControllers(stack, animated: false)
            }
            return
        }
    }

    /// 监听对话与活跃项目未读总数（跟随当前服务器筛选）并同步到底部原生 Tab 角标
    private func startObservingTabBadges() {
        let (chatsCount, projectsCount) = withObservationTracking {
            let connections = state.connections
            return (
                filterState.chatUnreadCount(in: connections),
                filterState.projectUnreadCount(in: connections)
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.startObservingTabBadges()
            }
        }
        applyTabBadges(chats: chatsCount, projects: projectsCount)
    }

    /// 把未读计数写入「对话 / 项目」原生 UITab 角标（已激活的 Tab 不显示；值未变时跳过，避免无谓触碰 UIKit TabBar 布局）
    private func applyTabBadges(chats: Int, projects: Int) {
        chatsUnreadCount = chats
        projectsUnreadCount = projects
        let selected = homeTabs.selectedTab
        if let chatsTab = tabEntry(.chats)?.tab {
            let badge = UnreadCountBadge.tabBadgeValue(for: chats, isSelected: chatsTab === selected)
            if chatsTab.badgeValue != badge { chatsTab.badgeValue = badge }
        }
        if let projectsTab = tabEntry(.projects)?.tab {
            let badge = UnreadCountBadge.tabBadgeValue(for: projects, isSelected: projectsTab === selected)
            if projectsTab.badgeValue != badge { projectsTab.badgeValue = badge }
        }
    }

    /// 程序化切换 Tab 后同步角标（用户点击切换走 `didSelect`）
    private func selectHomeTab(_ tab: UITab) {
        homeTabs.selectedTab = tab
        applyTabBadges(chats: chatsUnreadCount, projects: projectsUnreadCount)
    }

    /// 监听分享、深链、应用内横幅与控制中心的跳转请求：由容器控制器常驻监听，避免栈底根视图离屏后暂停 `.onChange`
    private func startObservingNavigationRequest() {
        let pendingTarget = withObservationTracking {
            NavigationRequest.shared.target
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.startObservingNavigationRequest()
            }
        }
        guard let pendingTarget else { return }
        NavigationRequest.shared.target = nil
        handleNavigationRequest(pendingTarget)
    }

    /// 统一处理导航请求：项目会话重建规范三层栈，单聊会话重建两层栈，项目回退直达项目主页
    private func handleNavigationRequest(_ target: NavigationRequestTarget) {
        switch target {
        case .conversation(let ref, let projectId):
            guard let resolved = resolveRef(ref),
                  let connection = state.pool.connection(for: resolved),
                  let chat = dequeueController(for: resolved) else { return }
            let thread = connection.session.mirror.thread(id: resolved.conversationId)
            if let effectiveProjectId = thread?.projectId ?? projectId, !effectiveProjectId.isEmpty,
               let entry = tabEntry(.projects) {
                let nav = entry.navigationController
                dismissPresentedModals(for: nav)
                let home = existingProjectHomeController(
                    serverId: connection.id,
                    projectId: effectiveProjectId,
                    target: nav
                ) ?? makeProjectHomeController(for: connection, projectId: effectiveProjectId)
                home.updateDynamicTypeSize(dynamicTypeSize)
                detachFromOtherNavigationStackIfNeeded(chat, target: nav)
                selectHomeTab(entry.tab)
                setNavigationStack([entry.rootController, home, chat], on: nav)
            } else if let entry = tabEntry(.chats) {
                let nav = entry.navigationController
                dismissPresentedModals(for: nav)
                detachFromOtherNavigationStackIfNeeded(chat, target: nav)
                selectHomeTab(entry.tab)
                setNavigationStack([entry.rootController, chat], on: nav)
            } else {
                return
            }
            syncVisibleConversation()
            pruneStaleCachedControllers()
            scheduleIdlePrewarmIfNeeded()
        case .project(let homeRef):
            let serverId = homeRef.serverId.isEmpty ? state.connections.first?.id : homeRef.serverId
            guard let serverId,
                  let connection = state.pool.connection(for: serverId),
                  let entry = tabEntry(.projects) else { return }
            let nav = entry.navigationController
            dismissPresentedModals(for: nav)
            let home = existingProjectHomeController(
                serverId: connection.id,
                projectId: homeRef.projectId,
                target: nav
            ) ?? makeProjectHomeController(for: connection, projectId: homeRef.projectId)
            home.updateDynamicTypeSize(dynamicTypeSize)
            selectHomeTab(entry.tab)
            setNavigationStack([entry.rootController, home], on: nav)
            syncVisibleConversation()
            pruneStaleCachedControllers()
            scheduleIdlePrewarmIfNeeded()
        }
    }

    /// 收起当前容器与目标导航栈上的模态页
    private func dismissPresentedModals(for nav: UINavigationController) {
        if nav.presentedViewController != nil { nav.dismiss(animated: false) }
        if homeTabs.presentedViewController != nil { homeTabs.dismiss(animated: false) }
        if presentedViewController != nil { dismiss(animated: false) }
    }

    /// 复用既有项目主页控制器（若挂在其他 Tab 栈先摘除），避免深链重建页面
    private func existingProjectHomeController(
        serverId: String,
        projectId: String,
        target nav: UINavigationController
    ) -> ProjectHomeHostingController? {
        for candidateNav in allNavigationControllers {
            guard let index = candidateNav.viewControllers.firstIndex(where: {
                guard let page = $0 as? ProjectHomeHostingController else { return false }
                return page.serverId == serverId && page.projectId == projectId
            }) else { continue }
            let page = candidateNav.viewControllers[index] as? ProjectHomeHostingController
            if candidateNav !== nav {
                var stack = candidateNav.viewControllers
                stack.remove(at: index)
                candidateNav.setViewControllers(stack, animated: false)
            }
            return page
        }
        return nil
    }

    /// 重建导航栈：实例序列一致时跳过，统一禁用动画避免跨栈过渡期残留旧页
    private func setNavigationStack(_ stack: [UIViewController], on nav: UINavigationController) {
        let same = nav.viewControllers.count == stack.count
            && zip(nav.viewControllers, stack).allSatisfy { $0 === $1 }
        guard !same else { return }
        nav.setViewControllers(stack, animated: false)
    }

    /// 解析系统入口传来的引用：旧单值缺省 serverId 时回退到首台连接
    private func resolveRef(_ ref: ConversationRef) -> ConversationRef? {
        if ref.serverId.isEmpty {
            guard let first = state.connections.first else { return nil }
            return ConversationRef(serverId: first.id, conversationId: ref.conversationId)
        }
        guard let connection = state.pool.connection(for: ref) else { return nil }
        return ConversationRef(serverId: connection.id, conversationId: ref.conversationId)
    }

    /// 弹出会话详情 Sheet（点击顶栏头像胶囊，挂在当前导航控制器上，已有模态页时不重复弹出）
    private func presentDetail(for ref: ConversationRef) {
        guard let connection = state.pool.connection(for: ref) else { return }
        let nav = activeNavigationController
        guard nav.presentedViewController == nil else { return }
        let detail = NavigationStack {
            ConversationDetailView(
                session: connection.session,
                serverName: state.connections.count >= 2 ? state.serverTitle(for: connection.id) : "",
                conversationId: ref.conversationId
            )
        }
        .dynamicTypeSize(dynamicTypeSize)
        .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = UIHostingController(rootView: AnyView(detail))
        vc.modalPresentationStyle = .pageSheet
        nav.present(vc, animated: true)
    }

    /// 搜索结果里的制品按 kind 统一分派预览
    private func presentArtifact(_ entry: ArtifactEntry<ConversationModels>) {
        ArtifactPreviewPresenter.present(
            reference: ArtifactReference(id: entry.meta.id),
            meta: entry.meta,
            serverId: entry.serverId,
            session: entry.connection.session,
            from: self,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    private func makeRootView(section: HomeSection) -> AnyView {
        AnyView(
            BotListView(
                state: state,
                section: section,
                filter: filterState,
                onSelectConversation: { [weak self] ref in
                    self?.pushConversation(ref)
                },
                onOpenConversationFromRoot: { [weak self] ref in
                    self?.pushConversation(ref, resetToRoot: true)
                },
                onLocateMessage: { [weak self] ref, target in
                    self?.pushConversation(ref, jumpTarget: target)
                },
                onOpenProject: { [weak self] connection, projectId in
                    self?.pushProjectHome(for: connection, projectId: projectId)
                },
                onNewProjectThread: { [weak self] connection, projectId, bot in
                    self?.pushProjectDraft(for: connection, projectId: projectId, bot: bot)
                },
                onOpenProjectThread: { [weak self] connection, projectId, threadId in
                    self?.pushProjectConversation(for: connection, projectId: projectId, conversationId: threadId)
                },
                onOpenSettings: { [weak self] in
                    self?.onOpenSettings()
                },
                onOpenSearch: { [weak self] in
                    self?.openSearch()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeSearchRootView(scope: HomeSearchScope) -> AnyView {
        AnyView(
            HomeSearchView(
                scope: scope,
                state: state,
                filter: filterState,
                search: searchModel,
                onSelectConversation: { [weak self] ref in
                    self?.pushConversation(ref)
                },
                onLocateMessage: { [weak self] ref, target in
                    self?.pushConversation(ref, jumpTarget: target)
                },
                onOpenProject: { [weak self] connection, projectId in
                    self?.pushProjectHome(for: connection, projectId: projectId)
                },
                onOpenArtifact: { [weak self] entry in
                    self?.presentArtifact(entry)
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 当前全部连接的可运行话题引用：私聊与活跃项目话题，排除归档中 / 已归档项目话题（用于预热与缓存存活）
    private func allOpenRefs() -> [ConversationRef] {
        var defaults: [ConversationRef] = []
        var others: [ConversationRef] = []
        for connection in state.connections {
            for thread in connection.session.mirror.runnableThreads {
                let ref = ConversationRef(serverId: connection.id, conversationId: thread.id)
                if thread.isDefault {
                    defaults.append(ref)
                } else {
                    others.append(ref)
                }
            }
        }
        return defaults + others
    }

    private func controller(for ref: ConversationRef) -> ChatViewController? {
        guard let connection = state.pool.connection(for: ref) else { return nil }
        if let existing = cachedControllers[ref], existing.session === connection.session {
            existing.updateDynamicTypeSize(dynamicTypeSize)
            return existing
        }
        if let stale = cachedControllers.removeValue(forKey: ref) {
            detachFromStaging(stale)
        }
        let vc = ChatViewController(
            session: connection.session,
            models: connection.conversationModels,
            serverId: connection.id,
            conversationId: ref.conversationId,
            dynamicTypeSize: dynamicTypeSize,
            onOpenDetail: { [weak self] in self?.presentDetail(for: ref) },
            onSelectThread: { [weak self] threadId in
                self?.replaceTopConversation(
                    with: ConversationRef(serverId: connection.id, conversationId: threadId)
                )
            }
        )
        // 进入二级聊天页时按系统标准隐藏底部 Tab Bar
        vc.hidesBottomBarWhenPushed = true
        cachedControllers[ref] = vc
        return vc
    }

    /// 取得会话控制器并同步保活池（命中缓存复用；清理被 LRU 淘汰的栈外控制器）
    private func dequeueController(for ref: ConversationRef) -> ChatViewController? {
        guard let connection = state.pool.connection(for: ref) else { return nil }
        let normalized = ConversationRef(serverId: connection.id, conversationId: ref.conversationId)
        guard let vc = controller(for: normalized) else { return nil }
        detachFromStaging(vc)
        if stagingView.subviews.isEmpty {
            stagingView.isHidden = true
        }
        vc.setPrewarming(false)

        let key = normalized.compositeKey
        let evicted = mountPool.touch(key)
        for oldKey in evicted where oldKey != key {
            if let oldRef = cachedControllers.keys.first(where: { $0.compositeKey == oldKey }),
               let oldVC = cachedControllers[oldRef], !isInNavigationStack(oldVC) {
                detachFromStaging(oldVC)
                cachedControllers.removeValue(forKey: oldRef)
            }
        }
        return vc
    }

    /// 复用的 ChatViewController 若仍挂在另一个 Tab 的导航栈中，先让旧栈回根，避免同一实例跨栈推入引发 UIKit 崩溃
    private func detachFromOtherNavigationStackIfNeeded(_ vc: ChatViewController, target nav: UINavigationController) {
        guard let current = vc.navigationController, current !== nav else { return }
        if current.presentedViewController != nil {
            current.dismiss(animated: false)
        }
        current.popToRootViewController(animated: false)
    }

    /// 就地替换栈顶聊天页为目标话题：只替换栈顶，保留其下页面
    func replaceTopConversation(with ref: ConversationRef, in targetNav: UINavigationController? = nil) {
        guard let vc = dequeueController(for: ref) else { return }
        let nav = targetNav ?? activeNavigationController
        detachFromOtherNavigationStackIfNeeded(vc, target: nav)
        if nav.topViewController === vc {
            syncVisibleConversation()
            return
        }
        var stack = nav.viewControllers
        if stack.isEmpty {
            stack = [vc]
        } else {
            stack[stack.count - 1] = vc
        }
        nav.setViewControllers(stack, animated: false)
        syncVisibleConversation()
        pruneStaleCachedControllers()
        scheduleIdlePrewarmIfNeeded()
    }

    /// 空闲预热候选顺序：按当前连接顺序的开放可运行话题
    private func prewarmRefs() -> [ConversationRef] {
        allOpenRefs()
    }

    /// 快照就绪后按连接与侧栏顺序空闲预挂载未挂载的顶部会话，与 Mac 端共用 `ConversationMountPool` 节拍
    private func scheduleIdlePrewarmIfNeeded() {
        let keys = prewarmRefs().map(\.compositeKey)
        guard prewarmTask == nil,
              mountPool.nextPrewarmCandidate(from: keys) != nil else { return }
        prewarmTask = Task { @MainActor [weak self] in
            defer { self?.prewarmTask = nil }
            try? await Task.sleep(for: ConversationMountPool.prewarmInitialDelay)
            while !Task.isCancelled, let self {
                let refs = self.prewarmRefs()
                let keys = refs.map(\.compositeKey)
                guard self.state.connections.contains(where: { $0.session.mirror.hasLoadedSnapshot }),
                      let nextKey = self.mountPool.nextPrewarmCandidate(from: keys),
                      let ref = refs.first(where: { $0.compositeKey == nextKey }) else { break }
                // 仅在栈顶为聊天页时暂停预热（停留在进展页等二级页时继续，便于续聊零延迟）
                if self.allNavigationControllers.contains(where: { $0.topViewController is ChatViewController }) || self.stagingView.bounds.width <= 0 {
                    try? await Task.sleep(for: ConversationMountPool.prewarmStepInterval)
                    continue
                }
                await self.prewarmController(for: ref)
                try? await Task.sleep(for: ConversationMountPool.prewarmStepInterval)
            }
        }
    }

    private func prewarmController(for ref: ConversationRef) async {
        let key = ref.compositeKey
        guard cachedControllers[ref] == nil else {
            mountPool.recordPrewarmed(key)
            return
        }
        guard let vc = controller(for: ref) else { return }
        mountPool.recordPrewarmed(key)
        guard view.window != nil, !isInNavigationStack(vc) else { return }

        // 短暂挂到隐藏的 stagingHost 完成首轮 UICollectionView 与卡片排版，随后立即卸下避免后台玻璃合成开销
        stagingView.isHidden = false
        vc.setPrewarming(true)
        stagingHost.addChild(vc)
        vc.view.frame = stagingView.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stagingView.addSubview(vc.view)
        vc.didMove(toParent: stagingHost)
        vc.view.setNeedsLayout()
        vc.view.layoutIfNeeded()

        try? await Task.sleep(for: Self.stagingLayoutSettleDelay)
        if !isInNavigationStack(vc) {
            detachFromStaging(vc)
        }
        if stagingView.subviews.isEmpty {
            stagingView.isHidden = true
        }
    }

    private func detachFromStaging(_ vc: UIViewController) {
        guard vc.parent === stagingHost else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
    }

    private func isInNavigationStack(_ vc: UIViewController) -> Bool {
        allNavigationControllers.contains { $0.viewControllers.contains(vc) }
    }

    private func evictInactiveControllers() {
        let activeKeys = Set(cachedControllers.compactMap { ref, vc in
            isInNavigationStack(vc) ? ref.compositeKey : nil
        })
        let evicted = mountPool.evictAll(except: activeKeys)
        for key in evicted {
            if let ref = cachedControllers.keys.first(where: { $0.compositeKey == key }),
               let vc = cachedControllers.removeValue(forKey: ref) {
                detachFromStaging(vc)
            }
        }
    }

    /// 同步当前可见聊天页所属会话（用于仅在打开的会话上显示提示与标记已读）
    private func syncVisibleConversation() {
        let visible = activeNavigationController.viewControllers.compactMap({ $0 as? ChatViewController }).last?.ref
        if state.visibleConversation != visible { state.visibleConversation = visible }
    }
}

extension ConversationStackContainerController: UINavigationControllerDelegate {
    /// 底部工具栏只给挂着底栏搜索框的根页显示，从搜索结果推入的二级页不带空工具栏
    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        let hidesToolbar = viewController.toolbarItems?.isEmpty ?? true
        guard navigationController.isToolbarHidden != hidesToolbar else { return }
        navigationController.setToolbarHidden(hidesToolbar, animated: animated)
    }

    /// 页面切换完成（含侧滑返回取消）后记下最上层聊天页的会话，并清理已退出导航栈的失效缓存控制器
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        syncVisibleConversation()
        pruneStaleCachedControllers()
        scheduleIdlePrewarmIfNeeded()
    }
}

extension ConversationStackContainerController: UITabBarControllerDelegate {
    /// 切换 Tab 后同步当前可见会话与缓存清理
    func tabBarController(_ tabBarController: UITabBarController, didSelect tab: UITab) {
        applyTabBadges(chats: chatsUnreadCount, projects: projectsUnreadCount)
        syncVisibleConversation()
        pruneStaleCachedControllers()
        scheduleIdlePrewarmIfNeeded()
    }
}

extension ConversationStackContainerController: UISearchResultsUpdating, UISearchControllerDelegate {
    /// 搜索框文字变化同步到共享查询状态
    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard searchModel.query != text else { return }
        searchModel.query = text
    }

    /// 搜索框展开后再聚焦，保证点顶栏按钮后键盘稳定弹出
    func didPresentSearchController(_ searchController: UISearchController) {
        DispatchQueue.main.async { searchController.searchBar.becomeFirstResponder() }
    }

    /// 收起搜索时清空查询词并摘下搜索框，顶栏恢复原有按钮
    func didDismissSearchController(_ searchController: UISearchController) {
        if !searchModel.query.isEmpty { searchModel.query = "" }
        detachSearch(searchController)
    }
}
