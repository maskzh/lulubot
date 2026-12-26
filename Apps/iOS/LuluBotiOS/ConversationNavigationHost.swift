import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生导航容器：用 `UINavigationController` 承接原生推入动画与侧滑返回，
/// 列表页使用系统标准导航栏，并复用与 Mac 同构的 `ConversationMountPool` 在空闲时预挂载顶部会话的 `ChatViewController`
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

    private var state: MobileState
    private var dynamicTypeSize: DynamicTypeSize
    private var onOpenSettings: () -> Void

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
    private var rootHostingController: UIHostingController<AnyView>!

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

        rootHostingController = UIHostingController(rootView: makeRootView())
        // 首页使用标准导航栏：标题左对齐且字号加大，右侧为独立「+」按钮与「服务器 + 筛选」按钮组
        rootHostingController.navigationItem.title = L10n.appName
        rootHostingController.navigationItem.largeTitleDisplayMode = .never
        // 浏览器样式：系统原生标题左对齐
        rootHostingController.navigationItem.style = .browser
        applyHomeTitleFont(to: rootHostingController.navigationItem)
        // 聊天页返回按钮只显示图标，不带文字
        rootHostingController.navigationItem.backButtonDisplayMode = .minimal
        navController.view.backgroundColor = .systemBackground
        navController.navigationBar.tintColor = .label
        navController.viewControllers = [rootHostingController]
        navController.delegate = self
        // 底部工具栏右侧为搜索按钮（点击原地展开搜索框）
        navController.setToolbarHidden(false, animated: false)
        addChild(navController)
        navController.view.frame = view.bounds
        navController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(navController.view)
        navController.didMove(toParent: self)

        startObservingNavigationRequest()
    }

    /// 首页标题字号（对齐系统 Large Title 下一档 Title 1：28pt 加粗）
    private static let homeTitleFontSize: CGFloat = 28

    /// 仅给首页导航项设置更大的标题字体（复制当前导航栏外观，避免影响二级页面）
    private func applyHomeTitleFont(to item: UINavigationItem) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: Self.homeTitleFontSize, weight: .bold),
        ]
        /// 复制外观并替换标题字体，原外观为空时返回 nil 沿用默认
        func adjusted(_ base: UINavigationBarAppearance?) -> UINavigationBarAppearance? {
            guard let copied = base?.copy() as? UINavigationBarAppearance else { return nil }
            copied.titleTextAttributes = attributes
            return copied
        }
        let navigationBar = navController.navigationBar
        item.standardAppearance = adjusted(navigationBar.standardAppearance)
        item.compactAppearance = adjusted(navigationBar.compactAppearance)
        item.scrollEdgeAppearance = adjusted(navigationBar.scrollEdgeAppearance)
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
        let bar = navController.navigationBar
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

        if typeSizeChanged {
            rootHostingController?.rootView = makeRootView()
            for vc in cachedControllers.values where isInNavigationStack(vc) {
                vc.updateDynamicTypeSize(dynamicTypeSize)
            }
            for vc in navController.viewControllers.compactMap({ $0 as? GeneratedContentViewController }) {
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

        let finishJump = { if let jumpTarget { vc.jump(to: jumpTarget) } }
        if resetToRoot {
            if navController.presentedViewController != nil {
                navController.dismiss(animated: false)
            }
            if navController.viewControllers.count == 2, navController.topViewController === vc {
                finishJump()
                return
            }
            if navController.viewControllers.contains(vc) {
                navController.popToViewController(vc, animated: animated)
                finishJump()
                return
            }
            navController.setViewControllers([rootHostingController, vc], animated: animated)
            finishJump()
            return
        }
        if navController.topViewController === vc {
            finishJump()
            return
        }
        if navController.viewControllers.contains(vc) {
            navController.popToViewController(vc, animated: animated)
            finishJump()
            return
        }
        navController.pushViewController(vc, animated: animated)
        finishJump()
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
            conversationId: ref.conversationId,
            onOpenThread: { [weak self] threadId in
                self?.pushConversation(
                    ConversationRef(serverId: connection.id, conversationId: threadId),
                    resetToRoot: true
                )
            }
        )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, connection.session.remoteFiles)
        let vc = UIHostingController(rootView: AnyView(detail))
        vc.navigationItem.largeTitleDisplayMode = .never
        navController.pushViewController(vc, animated: true)
    }

    /// 推入当前会话所属 Bot 的生成内容页（聊天页「更多」菜单入口）
    private func pushGeneratedContent(for ref: ConversationRef) {
        guard let connection = state.pool.connection(for: ref),
              let bot = connection.session.mirror.target(for: ref.conversationId)?.bot else { return }
        let filter = GeneratedContentBotFilter(serverId: connection.id, botId: bot.id, botName: bot.name)
        // 生成内容页顶栏无标题，返回按钮只显示图标（返回按钮样式由栈中上一页的导航项决定）
        navController.topViewController?.navigationItem.backButtonDisplayMode = .minimal
        let vc = GeneratedContentViewController(
            state: state,
            filter: filter,
            dynamicTypeSize: dynamicTypeSize,
            remoteFiles: connection.session.remoteFiles,
            onOpenSettings: { [weak self] in self?.onOpenSettings() }
        )
        navController.pushViewController(vc, animated: true)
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
                onLocateMessage: { [weak self] ref, target in
                    self?.pushConversation(ref, jumpTarget: target)
                },
                onOpenSettings: { [weak self] in
                    self?.onOpenSettings()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    /// 当前全部连接展开的开放话题引用：默认话题优先，其余按 Bot 内最近活跃顺序（用于预热与缓存存活）
    private func allOpenRefs() -> [ConversationRef] {
        var defaults: [ConversationRef] = []
        var others: [ConversationRef] = []
        for connection in state.connections {
            let mirror = connection.session.mirror
            for bot in mirror.bots {
                for thread in mirror.openThreads(for: bot.id) {
                    let ref = ConversationRef(serverId: connection.id, conversationId: thread.id)
                    if thread.isDefault {
                        defaults.append(ref)
                    } else {
                        others.append(ref)
                    }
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
            onSelectThread: { [weak self] threadId in
                self?.pushConversation(
                    ConversationRef(serverId: connection.id, conversationId: threadId),
                    resetToRoot: true
                )
            }
        )
        cachedControllers[ref] = vc
        return vc
    }

    /// 快照就绪后按连接与侧栏顺序空闲预挂载未挂载的顶部会话，与 Mac 端共用 `ConversationMountPool` 节拍
    private func scheduleIdlePrewarmIfNeeded() {
        let keys = allOpenRefs().map(\.compositeKey)
        guard prewarmTask == nil,
              mountPool.nextPrewarmCandidate(from: keys) != nil else { return }
        prewarmTask = Task { @MainActor [weak self] in
            defer { self?.prewarmTask = nil }
            try? await Task.sleep(for: ConversationMountPool.prewarmInitialDelay)
            while !Task.isCancelled, let self {
                let refs = self.allOpenRefs()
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
    /// 首页显示底部搜索工具栏；进入聊天页时隐藏底栏（生成内容页自行控制工具栏显隐）
    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        if viewController === rootHostingController {
            navigationController.setToolbarHidden(false, animated: animated)
        } else if viewController is ChatViewController {
            navigationController.setToolbarHidden(true, animated: animated)
        }
    }

    /// 页面切换完成（含侧滑返回取消）后记下最上层聊天页的会话，并清理已退出导航栈的失效缓存控制器
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        let visible = navigationController.viewControllers.compactMap { $0 as? ChatViewController }.last?.ref
        if state.visibleConversation != visible { state.visibleConversation = visible }
        pruneStaleCachedControllers()
    }
}
