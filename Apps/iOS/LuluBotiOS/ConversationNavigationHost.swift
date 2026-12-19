import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生标签与导航容器：用原生 `UITabBarController` 承载「Bots / Artifacts / Settings」三标签（纯图标），
/// 并在 TabBar 左侧悬浮独立「新建 Bot」玻璃按钮；
/// Bots 标签直接挂载 `UINavigationController` 承接原生推入、侧滑返回、`hidesBottomBarWhenPushed` 与 `keyboardLayoutGuide` 联动，
/// 并复用与 Mac 同构的 `ConversationMountPool` 在空闲时预挂载顶部会话的 `ChatViewController`
struct ConversationNavigationHost: UIViewControllerRepresentable {
    let state: MobileState
    /// 各连接会话列表与快照状态签名（驱动增删改排序会话时同步预热与缓存清理）
    let railSignature: String
    /// 各连接就绪状态签名（驱动左下角新建按钮可用态同步）
    let connectionReadinessSignature: String
    /// 所有连接未读总数（驱动 Bots Tab 角标同步）
    let totalUnreadCount: Int
    let dynamicTypeSize: DynamicTypeSize

    func makeUIViewController(context: Context) -> ConversationStackContainerController {
        ConversationStackContainerController(
            state: state,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    func updateUIViewController(_ controller: ConversationStackContainerController, context: Context) {
        _ = railSignature
        _ = connectionReadinessSignature
        controller.sync(
            state: state,
            totalUnreadCount: totalUnreadCount,
            dynamicTypeSize: dynamicTypeSize
        )
    }
}

@MainActor
final class ConversationStackContainerController: UITabBarController {
    /// 后台预挂载时等待 SwiftUI List / 图表完成首轮排版的停留时长
    private static let stagingLayoutSettleDelay: Duration = .milliseconds(60)
    /// 预挂载阶段临时占位容器的微弱不透明度（避免被 UIKit 当作完全隐藏而跳过布局）
    private static let stagingAlpha: CGFloat = 0.001
    /// 设置标签索引
    private static let settingsTabIndex = 2
    /// TabBar 左侧独立新建按钮的直径（正圆玻璃）
    private static let createButtonSize: CGFloat = 52
    /// TabBar 左侧独立新建按钮距屏幕左边缘的间距
    private static let createButtonLeading: CGFloat = 20
    /// TabBar 左侧独立新建按钮的 `+` 图标字号
    private static let createButtonSymbolPointSize: CGFloat = 20
    /// 判断 `tabBar.frame` 是否包含底部安全区的高度余量阈值
    private static let tabBarSafeAreaThreshold: CGFloat = 56
    /// 独立新建按钮显隐过渡时长
    private static let createButtonFadeDuration: TimeInterval = 0.2

    private var state: MobileState
    private var dynamicTypeSize: DynamicTypeSize

    /// 与 Mac 主窗口共用的 LRU 会话保活池（键为 ConversationRef 复合 key）
    private var mountPool = ConversationMountPool()
    /// 按跨服会话引用缓存的已预热 `ChatViewController`
    private var cachedControllers: [ConversationRef: ChatViewController] = [:]
    /// 空闲预挂载任务
    private var prewarmTask: Task<Void, Never>?

    /// 隐藏在底层的预挂载宿主（独立于 UINavigationController，避免后台预热干扰导航栈与键盘布局）
    private let stagingHost = UIViewController()
    private var stagingView: UIView { stagingHost.view }
    private let navController = UINavigationController()
    private let artifactsNavController = UINavigationController()
    private let settingsNavController = UINavigationController()
    private var rootHostingController: UIHostingController<AnyView>!
    private var artifactsHostingController: UIHostingController<AnyView>!
    private var settingsHostingController: UIHostingController<AnyView>!
    /// 位于 TabBar 左侧的独立新建 Bot/群聊按钮
    private var createButton: UIButton?

    init(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize
    ) {
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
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

        rootHostingController = UIHostingController(rootView: makeRootView())
        rootHostingController.navigationItem.title = L("Bots", "Bots")
        rootHostingController.navigationItem.largeTitleDisplayMode = .never
        navController.view.backgroundColor = .systemBackground
        navController.navigationBar.prefersLargeTitles = false
        navController.navigationBar.tintColor = .label
        navController.viewControllers = [rootHostingController]
        navController.delegate = self
        let botsTabItem = UITabBarItem(
            title: nil,
            image: UIImage(systemName: "bubble.left.and.bubble.right"),
            selectedImage: UIImage(systemName: "bubble.left.and.bubble.right.fill")
        )
        botsTabItem.accessibilityLabel = L("Bots", "Bots")
        navController.tabBarItem = botsTabItem

        artifactsHostingController = UIHostingController(rootView: makeArtifactsRootView())
        artifactsHostingController.navigationItem.title = L("Artifacts", "Artifacts")
        artifactsHostingController.navigationItem.largeTitleDisplayMode = .never
        artifactsNavController.view.backgroundColor = .systemBackground
        artifactsNavController.navigationBar.prefersLargeTitles = false
        artifactsNavController.navigationBar.tintColor = .label
        artifactsNavController.viewControllers = [artifactsHostingController]
        let artifactsTabItem = UITabBarItem(
            title: nil,
            image: UIImage(systemName: "square.grid.2x2"),
            selectedImage: UIImage(systemName: "square.grid.2x2.fill")
        )
        artifactsTabItem.accessibilityLabel = L("Artifacts", "Artifacts")
        artifactsNavController.tabBarItem = artifactsTabItem

        settingsHostingController = UIHostingController(rootView: makeSettingsRootView())
        settingsHostingController.navigationItem.title = L("设置", "Settings")
        settingsHostingController.navigationItem.largeTitleDisplayMode = .never
        settingsNavController.view.backgroundColor = .systemBackground
        settingsNavController.navigationBar.prefersLargeTitles = false
        settingsNavController.navigationBar.tintColor = .label
        settingsNavController.viewControllers = [settingsHostingController]
        let settingsTabItem = UITabBarItem(
            title: nil,
            image: UIImage(systemName: ServerSettingsView.symbolName),
            selectedImage: UIImage(systemName: "gearshape.fill")
        )
        settingsTabItem.accessibilityLabel = L("设置", "Settings")
        settingsNavController.tabBarItem = settingsTabItem

        viewControllers = [navController, artifactsNavController, settingsNavController]
        if state.connections.isEmpty {
            selectedIndex = Self.settingsTabIndex
        }
        setupCreateButton()
        updateUnreadBadge(state.totalUnreadCount)
        startObservingNavigationRequest()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutCreateButton()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        evictInactiveControllers()
    }

    func sync(
        state: MobileState,
        totalUnreadCount: Int,
        dynamicTypeSize: DynamicTypeSize
    ) {
        let typeSizeChanged = self.dynamicTypeSize != dynamicTypeSize
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        updateUnreadBadge(totalUnreadCount)
        createButton?.isEnabled = canCreate

        if typeSizeChanged {
            rootHostingController?.rootView = makeRootView()
            artifactsHostingController?.rootView = makeArtifactsRootView()
            settingsHostingController?.rootView = makeSettingsRootView()
            for vc in cachedControllers.values where isInNavigationStack(vc) {
                vc.updateDynamicTypeSize(dynamicTypeSize)
            }
            evictInactiveControllers()
        }

        // 若当前聊天页所属服务器已移除，关闭其模态页并退回根列表
        if let chat = navController.viewControllers.compactMap({ $0 as? ChatViewController }).last,
           state.pool.connection(for: chat.serverId) == nil {
            if navController.presentedViewController != nil {
                navController.dismiss(animated: false)
            }
            navController.popToRootViewController(animated: false)
        }

        pruneStaleCachedControllers()

        if state.connections.contains(where: { $0.session.mirror.hasLoadedSnapshot }) {
            scheduleIdlePrewarmIfNeeded()
        }
    }

    private func updateUnreadBadge(_ count: Int) {
        navController.tabBarItem.badgeValue = count > 0 ? "\(count)" : nil
    }

    /// 清理已删除会话或已移除服务器的栈外缓存控制器（sync 与返回列表时均调用，防止曾压栈的已删会话泄漏）
    private func pruneStaleCachedControllers() {
        let liveKeys = Set(allRailRefs().map(\.compositeKey))
        _ = mountPool.prune(keeping: liveKeys)
        for (ref, vc) in cachedControllers where !liveKeys.contains(ref.compositeKey) && !isInNavigationStack(vc) {
            detachFromStaging(vc)
            cachedControllers.removeValue(forKey: ref)
        }
    }

    /// 推入指定跨服会话：命中预热池时直接复用已排版好的控制器，零重建开销
    func pushConversation(_ ref: ConversationRef, resetToRoot: Bool = false, animated: Bool = true) {
        guard let connection = state.pool.connection(for: ref) else { return }
        let normalized = ConversationRef(serverId: connection.id, conversationId: ref.conversationId)
        guard let vc = controller(for: normalized) else { return }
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

        if selectedIndex != 0 {
            selectedIndex = 0
        }
        if resetToRoot {
            if navController.presentedViewController != nil {
                navController.dismiss(animated: false)
            }
            if navController.viewControllers.count == 2, navController.topViewController === vc {
                return
            }
            if navController.viewControllers.contains(vc) {
                navController.popToViewController(vc, animated: animated)
                return
            }
            navController.setViewControllers([rootHostingController, vc], animated: animated)
            return
        }
        if navController.topViewController === vc { return }
        if navController.viewControllers.contains(vc) {
            navController.popToViewController(vc, animated: animated)
            return
        }
        navController.pushViewController(vc, animated: animated)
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
            serverName: connection.displayName,
            conversationId: ref.conversationId
        )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = UIHostingController(rootView: AnyView(detail))
        vc.hidesBottomBarWhenPushed = true
        vc.navigationItem.largeTitleDisplayMode = .never
        navController.pushViewController(vc, animated: true)
    }

    private func openSettingsTab() {
        selectedIndex = Self.settingsTabIndex
    }

    private func makeRootView() -> AnyView {
        AnyView(
            BotListView(
                state: state,
                onSelectConversation: { [weak self] ref in
                    self?.pushConversation(ref)
                },
                onOpenConversationFromRoot: { [weak self] ref in
                    self?.pushConversation(ref, resetToRoot: true)
                },
                onOpenSettings: { [weak self] in
                    self?.openSettingsTab()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeArtifactsRootView() -> AnyView {
        AnyView(
            ArtifactsListView(
                state: state,
                onOpenSettings: { [weak self] in
                    self?.openSettingsTab()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeSettingsRootView() -> AnyView {
        AnyView(
            ServerSettingsView(state: state, showsCloseButton: false)
                .dynamicTypeSize(dynamicTypeSize)
        )
    }

    // MARK: - TabBar 左侧独立新建 Bot 按钮

    private var canCreate: Bool {
        state.connections.contains { $0.session.remoteConnected == true && !$0.session.mirror.creatableAgents.isEmpty }
    }

    private func setupCreateButton() {
        var config = UIButton.Configuration.glass()
        config.cornerStyle = .capsule
        config.baseForegroundColor = .label
        config.image = UIImage(
            systemName: "plus",
            withConfiguration: UIImage.SymbolConfiguration(pointSize: Self.createButtonSymbolPointSize, weight: .medium)
        )
        let button = UIButton(configuration: config)
        button.accessibilityLabel = L("新建 Bot", "New Bot")
        button.showsMenuAsPrimaryAction = true
        button.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                let build: @MainActor () -> [UIMenuElement] = {
                    guard let self else { return [] }
                    return NativeMenuBuilder.uiMenu(self.makeCreateMenu()).children
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { completion(build()) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                }
            }
        ])
        button.isEnabled = canCreate
        view.addSubview(button)
        createButton = button
    }

    private func layoutCreateButton() {
        guard let button = createButton else { return }
        view.bringSubviewToFront(button)
        let barFrame = tabBar.frame
        let safeBottom = view.safeAreaInsets.bottom
        let visualHeight = barFrame.height > safeBottom + Self.tabBarSafeAreaThreshold
            ? barFrame.height - safeBottom
            : barFrame.height
        let centerY = barFrame.minY + visualHeight / 2
        let size = Self.createButtonSize
        button.frame = CGRect(
            x: view.safeAreaInsets.left + Self.createButtonLeading,
            y: round(centerY - size / 2),
            width: size,
            height: size
        )
        updateCreateButtonVisibility(animated: false)
    }

    private func updateCreateButtonVisibility(animated: Bool) {
        guard let button = createButton else { return }
        let shouldShow = !tabBar.isHidden && navController.viewControllers.count <= 1
        let targetAlpha: CGFloat = shouldShow ? 1 : 0
        guard button.alpha != targetAlpha || button.isUserInteractionEnabled != shouldShow else { return }
        button.isUserInteractionEnabled = shouldShow
        if animated {
            UIView.animate(withDuration: Self.createButtonFadeDuration) {
                button.alpha = targetAlpha
            }
        } else {
            button.alpha = targetAlpha
        }
    }

    /// 独立新建按钮菜单：单服直接列 Agent 与新建群聊；多服按服务器分组展示
    private func makeCreateMenu() -> MenuModel {
        let connections = state.connections
        if connections.count == 1, let connection = connections.first {
            return createMenuModel(for: connection)
        }
        var groups: [MenuElement] = []
        for connection in connections {
            let mirror = connection.session.mirror
            guard connection.session.remoteConnected == true, !mirror.creatableAgents.isEmpty else { continue }
            var items: [MenuElement] = mirror.creatableAgents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) { [weak self] in
                    self?.createBot(agent: agent, connection: connection)
                }
            }
            if mirror.bots.count >= BotGroup.minMembers {
                items.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) { [weak self] in
                    self?.presentNewGroupSheet(for: connection)
                })
            }
            groups.append(.group(title: connection.displayName, items))
        }
        return MenuModel(elements: groups)
    }

    private func createMenuModel(for connection: ServerConnection<ConversationModels>) -> MenuModel {
        let mirror = connection.session.mirror
        var elements: [MenuElement] = [
            .group(title: L("新建 Bot", "New Bot"), mirror.creatableAgents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) { [weak self] in
                    self?.createBot(agent: agent, connection: connection)
                }
            })
        ]
        if mirror.bots.count >= BotGroup.minMembers {
            elements.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) { [weak self] in
                self?.presentNewGroupSheet(for: connection)
            })
        }
        return MenuModel(elements: elements)
    }

    private func createBot(agent: ExternalAgent, connection: ServerConnection<ConversationModels>) {
        Task {
            if let bot = await connection.session.createBot(.createBot(agent: agent)) {
                pushConversation(ConversationRef(serverId: connection.id, conversationId: bot.id))
            }
        }
    }

    private func presentNewGroupSheet(for connection: ServerConnection<ConversationModels>) {
        let form = NavigationStack {
            NewGroupForm(bots: connection.session.mirror.bots) { [weak self] draft in
                self?.dismiss(animated: true)
                Task { [weak self] in
                    if let group = await connection.session.createGroup(draft) {
                        self?.pushConversation(ConversationRef(serverId: connection.id, conversationId: group.id))
                    }
                }
            }
        }
        .dynamicTypeSize(dynamicTypeSize)
        present(UIHostingController(rootView: form), animated: true)
    }

    /// 当前全部连接按顺序展开的会话引用（用于预挂载与缓存清理）
    private func allRailRefs() -> [ConversationRef] {
        state.connections.flatMap { connection in
            connection.session.mirror.railIds.map {
                ConversationRef(serverId: connection.id, conversationId: $0)
            }
        }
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
            onOpenDetail: { [weak self] in self?.pushDetail(for: ref) }
        )
        vc.hidesBottomBarWhenPushed = true
        cachedControllers[ref] = vc
        return vc
    }

    /// 快照就绪后按连接与侧栏顺序空闲预挂载未挂载的顶部会话，与 Mac 端共用 `ConversationMountPool` 节拍
    private func scheduleIdlePrewarmIfNeeded() {
        let keys = allRailRefs().map(\.compositeKey)
        guard prewarmTask == nil,
              mountPool.nextPrewarmCandidate(from: keys) != nil else { return }
        prewarmTask = Task { @MainActor [weak self] in
            defer { self?.prewarmTask = nil }
            try? await Task.sleep(for: ConversationMountPool.prewarmInitialDelay)
            while !Task.isCancelled, let self {
                let refs = self.allRailRefs()
                let keys = refs.map(\.compositeKey)
                guard self.state.connections.contains(where: { $0.session.mirror.hasLoadedSnapshot }),
                      let nextKey = self.mountPool.nextPrewarmCandidate(from: keys),
                      let ref = refs.first(where: { $0.compositeKey == nextKey }) else { break }
                // 用户正在浏览聊天页或宿主视图尚未完成初次布局时不抢主线程
                if self.navController.viewControllers.count > 1 || self.stagingView.bounds.width <= 0 {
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
        navController.viewControllers.contains(vc)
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
}

extension ConversationStackContainerController: UINavigationControllerDelegate {
    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        let hiding = viewController.hidesBottomBarWhenPushed || navigationController.viewControllers.count > 1
        if let button = createButton {
            let targetAlpha: CGFloat = hiding ? 0 : 1
            button.isUserInteractionEnabled = !hiding
            if animated {
                UIView.animate(withDuration: Self.createButtonFadeDuration) {
                    button.alpha = targetAlpha
                }
            } else {
                button.alpha = targetAlpha
            }
        }
    }

    /// 页面切换完成（含侧滑返回取消）后记下最上层聊天页的会话，并清理已退出导航栈的失效缓存控制器
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        let visible = navigationController.viewControllers.compactMap { $0 as? ChatViewController }.last?.ref
        if state.visibleConversation != visible { state.visibleConversation = visible }
        updateCreateButtonVisibility(animated: false)
        pruneStaleCachedControllers()
    }
}
