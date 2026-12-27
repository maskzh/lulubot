import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生导航容器：原生 `UITabBarController` 承接「对话 / 项目 / 搜索」三个 Tab，每个 Tab 各自持有 `UINavigationController`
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

@MainActor
final class ConversationStackContainerController: UIViewController {
    /// 后台预挂载时等待 SwiftUI List / 图表完成首轮排版的停留时长
    private static let stagingLayoutSettleDelay: Duration = .milliseconds(60)
    /// 预挂载阶段临时占位容器的微弱不透明度（避免被 UIKit 当作完全隐藏而跳过布局）
    private static let stagingAlpha: CGFloat = 0.001
    /// 首页标题字号（对齐系统 Large Title 下一档 Title 1：28pt 加粗）
    private static let homeTitleFontSize: CGFloat = 28
    /// Tab Bar 图标的 SF Symbol 配置（19pt 中等字重，对齐系统底部 Tab Bar 图标尺寸与线条粗细）
    private static let tabIconSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 19, weight: .medium)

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
    private let chatsNav = UINavigationController()
    private let projectsNav = UINavigationController()
    private let searchNav = UINavigationController()
    private var chatsHost: UIHostingController<AnyView>!
    private var projectsHost: UIHostingController<AnyView>!
    private var searchHost: UIHostingController<AnyView>!
    private var chatsTab: UITab!
    private var projectsTab: UITab!
    private var searchTab: UISearchTab!
    /// 搜索 Tab 的查询状态（UISearchController 与 SwiftUI 结果列表双向绑定）
    private let searchState = HomeSearchState()
    /// 搜索 Tab 的原生搜索控制器（在 setupTabs 阶段就挂到 searchHost，首次点搜索即可激活）
    private var searchController: UISearchController?
    /// 三个 Tab 共用的服务器筛选状态
    private let filterState = HomeFilterState()

    init(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void
    ) {
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenSettings = onOpenSettings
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

        setupTabs()
        startObservingNavigationRequest()
    }

    /// 搭建原生 Tab Bar：对话、项目两个内容 Tab 与独立原生搜索角色
    private func setupTabs() {
        chatsHost = UIHostingController(rootView: makeRootView(section: .chats))
        projectsHost = UIHostingController(rootView: makeRootView(section: .projects))
        searchHost = UIHostingController(rootView: makeSearchRootView())
        chatsNav.viewControllers = [chatsHost]
        projectsNav.viewControllers = [projectsHost]
        searchNav.viewControllers = [searchHost]
        for nav in allNavigationControllers {
            nav.view.backgroundColor = .systemBackground
            nav.navigationBar.tintColor = .label
            nav.delegate = self
        }
        // 首页使用标准导航栏：标题左对齐且字号加大，右侧为独立「+」按钮与「服务器 + 筛选」按钮组
        configureHomeRoot(chatsHost, title: L10n.appName, navigationBar: chatsNav.navigationBar)
        configureHomeRoot(projectsHost, title: L("项目", "Projects"), navigationBar: projectsNav.navigationBar)
        configureHomeRoot(searchHost, title: L("搜索", "Search"), navigationBar: searchNav.navigationBar)
        configureSearchController()

        let chatsNav = self.chatsNav
        let projectsNav = self.projectsNav
        let searchNav = self.searchNav
        chatsTab = UITab(
            title: L("对话", "Chats"),
            image: outlineTabImage(systemName: "bubble.left.and.bubble.right"),
            identifier: "chats"
        ) { _ in chatsNav }
        projectsTab = UITab(
            title: L("项目", "Projects"),
            image: outlineTabImage(systemName: "folder"),
            identifier: "projects"
        ) { _ in projectsNav }
        searchTab = UISearchTab { _ in searchNav }
        // 点击独立搜索按钮自动展开并聚焦搜索框，取消搜索自动回到之前选中的 Tab
        searchTab.automaticallyActivatesSearch = true
        homeTabs.tabs = [chatsTab, projectsTab, searchTab]
        // 固定为底部 Tab Bar 模式，避免 iPad 上自动切换成侧栏
        homeTabs.mode = .tabBar
        homeTabs.tabBarMinimizeBehavior = .onScrollDown
        homeTabs.delegate = self
        #if DEBUG
        switch ProcessInfo.processInfo.environment["LULUBOT_DEBUG_HOME_SECTION"] {
        case "projects":
            homeTabs.selectedTab = projectsTab
        case "search":
            homeTabs.selectedTab = searchTab
        default:
            break
        }
        #endif
        addChild(homeTabs)
        homeTabs.view.frame = view.bounds
        homeTabs.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(homeTabs.view)
        homeTabs.didMove(toParent: self)
    }

    /// 将 SF Symbol 空心图标光栅化为按屏幕倍率渲染的模板图：iOS 26 Tab Bar 会把符号图自动换成 `.fill` 变体，
    /// 转成普通位图模板后由系统按选中态 / 深浅色统一着色，同时保持尺寸、字重与 @3x 清晰度
    private func outlineTabImage(systemName: String) -> UIImage? {
        let config = Self.tabIconSymbolConfiguration
        guard let symbol = UIImage(systemName: systemName, withConfiguration: config) else { return nil }
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : (view.window?.screen.scale ?? 3)
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: symbol.size, format: format)
        return renderer.image { _ in
            symbol.draw(in: CGRect(origin: .zero, size: symbol.size))
        }.withRenderingMode(.alwaysTemplate)
    }

    /// 首页根页导航项：标题左对齐（browser 样式）、更大标题字号与图标返回
    private func configureHomeRoot(_ host: UIHostingController<AnyView>, title: String, navigationBar: UINavigationBar) {
        host.navigationItem.title = title
        host.navigationItem.largeTitleDisplayMode = .never
        host.navigationItem.style = .browser
        applyHomeTitleFont(to: host.navigationItem, navigationBar: navigationBar)
        host.navigationItem.backButtonDisplayMode = .minimal
    }

    /// 在 setupTabs 阶段就把搜索控制器挂到搜索 Tab 根页导航项，保证首次点击独立搜索按钮即可激活搜索框
    private func configureSearchController() {
        let controller = UISearchController(searchResultsController: nil)
        controller.searchResultsUpdater = self
        controller.delegate = self
        controller.obscuresBackgroundDuringPresentation = false
        controller.searchBar.autocapitalizationType = .none
        controller.searchBar.autocorrectionType = .no
        controller.searchBar.placeholder = HomeSearchView.placeholder
        controller.searchBar.text = searchState.query
        searchHost.navigationItem.searchController = controller
        searchHost.navigationItem.hidesSearchBarWhenScrolling = false
        searchController = controller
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

    /// 全部 Tab 的导航栈
    private var allNavigationControllers: [UINavigationController] {
        [chatsNav, projectsNav, searchNav]
    }

    /// 当前选中 Tab 的导航栈：推入聊天页 / 详情页 / 生成内容页都落在当前 Tab 的栈内
    private var activeNavigationController: UINavigationController {
        if let selected = homeTabs.selectedTab, selected === projectsTab { return projectsNav }
        if let selected = homeTabs.selectedTab, selected === searchTab { return searchNav }
        return chatsNav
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
        if let searchController, searchController.searchBar.text != searchState.query {
            searchController.searchBar.text = searchState.query
        }

        if typeSizeChanged {
            chatsHost?.rootView = makeRootView(section: .chats)
            projectsHost?.rootView = makeRootView(section: .projects)
            searchHost?.rootView = makeSearchRootView()
            for vc in cachedControllers.values where isInNavigationStack(vc) {
                vc.updateDynamicTypeSize(dynamicTypeSize)
            }
            for nav in allNavigationControllers {
                for vc in nav.viewControllers.compactMap({ $0 as? GeneratedContentViewController }) {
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
        if let connection = state.pool.connection(for: ref),
           let projectId = connection.session.mirror.thread(id: ref.conversationId)?.projectId,
           !projectId.isEmpty {
            connection.session.mirror.recordVisitedThread(ref.conversationId)
            pushProjectConversation(
                vc,
                connection: connection,
                projectId: projectId,
                jumpTarget: jumpTarget,
                resetToRoot: resetToRoot,
                animated: animated,
                nav: nav
            )
            return
        }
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

    /// 推入项目话题：保证导航栈为 [根页, 该项目进展页, 聊天页]，满足项目聊天页下一层恒为进展页
    private func pushProjectConversation(
        _ vc: ChatViewController,
        connection: ServerConnection<ConversationModels>,
        projectId: String,
        jumpTarget: TranscriptJumpTarget?,
        resetToRoot: Bool,
        animated: Bool,
        nav: UINavigationController
    ) {
        let finishJump = { if let jumpTarget { vc.jump(to: jumpTarget) } }
        let serverId = connection.id
        let matchesProgress: (UIViewController) -> Bool = { candidate in
            guard let progress = candidate as? ProjectProgressHostingController else { return false }
            return progress.serverId == serverId && progress.projectId == projectId
        }
        if !resetToRoot, nav.topViewController === vc {
            finishJump()
            return
        }
        if resetToRoot, nav.presentedViewController != nil {
            nav.dismiss(animated: false)
        }
        let base = resetToRoot ? Array(nav.viewControllers.prefix(1)) : nav.viewControllers
        guard let root = base.first else {
            nav.setViewControllers([vc], animated: animated)
            finishJump()
            return
        }
        let target = ProjectNavigationStack.stackForProjectConversation(
            vc,
            current: base,
            root: root,
            newProgress: makeProjectProgressController(for: connection, projectId: projectId),
            matchesProgress: matchesProgress
        )
        if !resetToRoot, let index = nav.viewControllers.firstIndex(where: { $0 === vc }) {
            if index > 0, matchesProgress(nav.viewControllers[index - 1]) {
                nav.popToViewController(vc, animated: animated)
            } else {
                nav.setViewControllers(target, animated: animated)
            }
            finishJump()
            return
        }
        let currentIsTargetPrefix = target.count == nav.viewControllers.count + 1
            && zip(target, nav.viewControllers).allSatisfy { $0.0 === $0.1 }
        let isCurrentTarget = nav.viewControllers.count == target.count
            && zip(nav.viewControllers, target).allSatisfy { $0.0 === $0.1 }
        if !resetToRoot, currentIsTargetPrefix {
            nav.pushViewController(vc, animated: animated)
        } else if !isCurrentTarget {
            nav.setViewControllers(target, animated: animated)
        }
        finishJump()
    }

    /// 推入项目进展页（项目列表 / 搜索项目 / 已归档入口共用），不直接进入聊天页
    func pushProjectProgress(serverId: String, projectId: String) {
        guard let connection = state.pool.connection(for: ConversationRef(serverId: serverId, conversationId: projectId)) else { return }
        let nav = activeNavigationController
        if let top = nav.topViewController as? ProjectProgressHostingController,
           top.serverId == connection.id, top.projectId == projectId {
            return
        }
        let vc = makeProjectProgressController(for: connection, projectId: projectId)
        if nav.viewControllers.isEmpty {
            nav.setViewControllers([vc], animated: true)
        } else {
            nav.pushViewController(vc, animated: true)
        }
    }

    /// 构造项目进展页宿主控制器（标题为项目名、隐藏底部 Tab Bar）
    private func makeProjectProgressController(
        for connection: ServerConnection<ConversationModels>,
        projectId: String
    ) -> ProjectProgressHostingController {
        let ref = ConversationRef(serverId: connection.id, conversationId: projectId)
        let page = ProjectProgressPage(
            session: connection.session,
            projectId: projectId,
            onOpenThread: { [weak self] threadId in
                self?.pushConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
            },
            onOpenInfo: { [weak self] in
                self?.pushProjectInfo(for: ref, projectId: projectId)
            }
        )
        .dynamicTypeSize(dynamicTypeSize)
        .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = ProjectProgressHostingController(serverId: connection.id, projectId: projectId, rootView: AnyView(page))
        vc.navigationItem.largeTitleDisplayMode = .never
        vc.navigationItem.backButtonDisplayMode = .minimal
        vc.hidesBottomBarWhenPushed = true
        return vc
    }

    /// 监听分享与控制中心的深链跳转请求：由容器控制器常驻监听，避免栈底根视图离屏后暂停 `.onChange`
    private func startObservingNavigationRequest() {
        let pendingRef = withObservationTracking {
            NavigationRequest.shared.conversationRef
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.startObservingNavigationRequest()
            }
        }
        guard let pendingRef else { return }
        NavigationRequest.shared.conversationRef = nil
        guard let resolved = resolveRef(pendingRef) else { return }
        pushConversation(resolved, resetToRoot: true, animated: view.window != nil)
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

    /// 推入会话详情页（点击顶栏头像胶囊）
    private func pushDetail(for ref: ConversationRef) {
        guard let connection = state.pool.connection(for: ref) else { return }
        let detail = ConversationDetailView(
            session: connection.session,
            serverName: state.serverTitle(for: connection.id),
            conversationId: ref.conversationId
        )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = UIHostingController(rootView: AnyView(detail))
        vc.navigationItem.largeTitleDisplayMode = .never
        vc.hidesBottomBarWhenPushed = true
        activeNavigationController.pushViewController(vc, animated: true)
    }

    /// 推入项目信息页（点顶栏项目胶囊与「更多」菜单「项目信息」共用，与 Bot 详情页一样压入当前导航栈）
    private func pushProjectInfo(for ref: ConversationRef, projectId: String) {
        guard let connection = state.pool.connection(for: ref) else { return }
        let page = ProjectInfoPage(session: connection.session, projectId: projectId)
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = UIHostingController(rootView: AnyView(page))
        vc.navigationItem.largeTitleDisplayMode = .never
        vc.hidesBottomBarWhenPushed = true
        activeNavigationController.pushViewController(vc, animated: true)
    }

    /// 推入当前会话所属 Bot 的生成内容页（聊天页「更多」菜单入口）
    private func pushGeneratedContent(for ref: ConversationRef) {
        guard let connection = state.pool.connection(for: ref),
              let bot = connection.session.mirror.target(for: ref.conversationId)?.bot else { return }
        let filter = GeneratedContentBotFilter(serverId: connection.id, botId: bot.id, botName: bot.name)
        let nav = activeNavigationController
        // 生成内容页顶栏无标题，返回按钮只显示图标（返回按钮样式由栈中上一页的导航项决定）
        nav.topViewController?.navigationItem.backButtonDisplayMode = .minimal
        let vc = GeneratedContentViewController(
            state: state,
            filter: filter,
            dynamicTypeSize: dynamicTypeSize,
            remoteFiles: connection.session.remoteFiles,
            onOpenSettings: { [weak self] in self?.onOpenSettings() }
        )
        vc.hidesBottomBarWhenPushed = true
        nav.pushViewController(vc, animated: true)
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
                onOpenProjectProgress: { [weak self] serverId, projectId in
                    self?.pushProjectProgress(serverId: serverId, projectId: projectId)
                },
                onOpenSettings: { [weak self] in
                    self?.onOpenSettings()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeSearchRootView() -> AnyView {
        AnyView(
            HomeSearchView(
                state: state,
                searchState: searchState,
                filter: filterState,
                onSelectConversation: { [weak self] ref in
                    self?.pushConversation(ref)
                },
                onLocateMessage: { [weak self] ref, target in
                    self?.pushConversation(ref, jumpTarget: target)
                },
                onOpenProjectProgress: { [weak self] serverId, projectId in
                    self?.pushProjectProgress(serverId: serverId, projectId: projectId)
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
            onOpenDetail: { [weak self] in self?.pushDetail(for: ref) },
            onOpenGeneratedContent: { [weak self] in self?.pushGeneratedContent(for: ref) },
            onOpenProjectInfo: { [weak self] projectId in self?.pushProjectInfo(for: ref, projectId: projectId) },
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

    /// 就地替换栈顶聊天页为目标话题：只替换栈顶，保留其下的项目进展页
    func replaceTopConversation(with ref: ConversationRef) {
        guard let vc = dequeueController(for: ref) else { return }
        let nav = activeNavigationController
        detachFromOtherNavigationStackIfNeeded(vc, target: nav)
        if let connection = state.pool.connection(for: ref) {
            connection.session.mirror.recordVisitedThread(ref.conversationId)
        }
        if nav.topViewController === vc {
            syncVisibleConversation()
            return
        }
        nav.setViewControllers(ProjectNavigationStack.replacingTop(in: nav.viewControllers, with: vc), animated: false)
        syncVisibleConversation()
        pruneStaleCachedControllers()
        scheduleIdlePrewarmIfNeeded()
    }

    /// 空闲预热候选顺序：若当前停留在某项目进展页，把该项目续聊目标话题排到最前
    private func prewarmRefs() -> [ConversationRef] {
        var refs = allOpenRefs()
        guard let progress = activeNavigationController.topViewController as? ProjectProgressHostingController,
              let connection = state.pool.connection(for: ConversationRef(serverId: progress.serverId, conversationId: progress.projectId)),
              let thread = connection.session.mirror.projectResumeThread(
                  for: progress.projectId,
                  lastVisitedThreadId: connection.session.mirror.lastVisitedThreadByProject[progress.projectId]
              ),
              connection.session.mirror.runnableThreads.contains(where: { $0.id == thread.id }) else { return refs }
        let priority = ConversationRef(serverId: connection.id, conversationId: thread.id)
        refs.removeAll { $0 == priority }
        refs.insert(priority, at: 0)
        return refs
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

    private func clearAllCachedControllers() {
        prewarmTask?.cancel()
        prewarmTask = nil
        for vc in cachedControllers.values {
            detachFromStaging(vc)
        }
        cachedControllers.removeAll()
        mountPool.evictAll()
    }

    /// 同步当前可见聊天页所属会话（用于仅在打开的会话上显示提示与标记已读），同时记录项目最近访问话题
    private func syncVisibleConversation() {
        let visible = activeNavigationController.viewControllers.compactMap({ $0 as? ChatViewController }).last?.ref
        if let visible, let connection = state.pool.connection(for: visible) {
            connection.session.mirror.recordVisitedThread(visible.conversationId)
        }
        if state.visibleConversation != visible { state.visibleConversation = visible }
    }
}

extension ConversationStackContainerController: UINavigationControllerDelegate {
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
        syncVisibleConversation()
        pruneStaleCachedControllers()
        scheduleIdlePrewarmIfNeeded()
    }
}

extension ConversationStackContainerController: UISearchResultsUpdating, UISearchControllerDelegate {
    /// 搜索框文字变化同步到共享查询状态
    func updateSearchResults(for searchController: UISearchController) {
        let text = searchController.searchBar.text ?? ""
        guard searchState.query != text else { return }
        searchState.query = text
    }

    /// 取消搜索时清空查询词，回到未搜索的空态
    func didDismissSearchController(_ searchController: UISearchController) {
        guard !searchState.query.isEmpty else { return }
        searchState.query = ""
    }
}
