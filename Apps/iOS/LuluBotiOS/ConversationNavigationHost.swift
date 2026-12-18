import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生导航容器：用 `UINavigationController` 承接原生推入动画与侧滑返回，
/// 并复用与 Mac 同构的 `ConversationMountPool` 在空闲时预挂载顶部会话的 `ChatViewController`，
/// 多服务器模式下以 `ConversationRef` 区分不同服务器上的会话，按 serverId 取对应连接的 session 与模型
struct ConversationNavigationHost: UIViewControllerRepresentable {
    let state: MobileState
    /// 各连接会话列表与快照状态签名（驱动增删改排序会话时同步预热与缓存清理）
    let railSignature: String
    let dynamicTypeSize: DynamicTypeSize
    let onOpenSettings: () -> Void
    let onTabBarVisibilityChanged: (Bool) -> Void

    func makeUIViewController(context: Context) -> ConversationStackContainerController {
        ConversationStackContainerController(
            state: state,
            dynamicTypeSize: dynamicTypeSize,
            onOpenSettings: onOpenSettings,
            onTabBarVisibilityChanged: onTabBarVisibilityChanged
        )
    }

    func updateUIViewController(_ controller: ConversationStackContainerController, context: Context) {
        _ = railSignature
        controller.sync(
            state: state,
            dynamicTypeSize: dynamicTypeSize,
            onOpenSettings: onOpenSettings,
            onTabBarVisibilityChanged: onTabBarVisibilityChanged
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
    private var onTabBarVisibilityChanged: (Bool) -> Void

    /// 与 Mac 主窗口共用的 LRU 会话保活池（键为 ConversationRef 复合 key）
    private var mountPool = ConversationMountPool()
    /// 按跨服会话引用缓存的已预热 `ChatViewController`
    private var cachedControllers: [ConversationRef: ChatViewController] = [:]
    /// 空闲预挂载任务
    private var prewarmTask: Task<Void, Never>?

    /// 隐藏在导航控制器底层的预挂载容器（仅在单次预热排版期间短暂挂载，完成后即隐藏避免 Liquid Glass 后台合成开销）
    private let stagingView = UIView()
    private let navController = UINavigationController()
    private var rootHostingController: UIHostingController<AnyView>!

    init(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void,
        onTabBarVisibilityChanged: @escaping (Bool) -> Void
    ) {
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenSettings = onOpenSettings
        self.onTabBarVisibilityChanged = onTabBarVisibilityChanged
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()

        stagingView.frame = view.bounds
        stagingView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stagingView.isUserInteractionEnabled = false
        stagingView.alpha = Self.stagingAlpha
        stagingView.isHidden = true
        view.addSubview(stagingView)

        rootHostingController = UIHostingController(rootView: makeRootView())
        rootHostingController.title = L("Bots", "Bots")
        rootHostingController.navigationItem.largeTitleDisplayMode = .never
        navController.view.backgroundColor = .systemBackground
        navController.navigationBar.prefersLargeTitles = false
        navController.navigationBar.tintColor = .label
        navController.viewControllers = [rootHostingController]
        navController.delegate = self
        addChild(navController)
        navController.view.frame = view.bounds
        navController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(navController.view)
        navController.didMove(toParent: self)
        startObservingNavigationRequest()
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        evictInactiveControllers()
    }

    func sync(
        state: MobileState,
        dynamicTypeSize: DynamicTypeSize,
        onOpenSettings: @escaping () -> Void,
        onTabBarVisibilityChanged: @escaping (Bool) -> Void
    ) {
        let typeSizeChanged = self.dynamicTypeSize != dynamicTypeSize
        self.state = state
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenSettings = onOpenSettings
        self.onTabBarVisibilityChanged = onTabBarVisibilityChanged

        if typeSizeChanged {
            rootHostingController?.rootView = makeRootView()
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
        vc.navigationItem.largeTitleDisplayMode = .never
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
                onOpenSettings: { [weak self] in
                    self?.onOpenSettings()
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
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

        // 短暂挂到导航栏底层的不可见容器完成首轮 UICollectionView 与卡片排版，随后立即卸下避免后台玻璃合成开销
        stagingView.isHidden = false
        vc.setPrewarming(true)
        addChild(vc)
        vc.view.frame = stagingView.bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stagingView.addSubview(vc.view)
        vc.didMove(toParent: self)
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
        guard vc.parent === self else { return }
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
    /// 进入聊天页时立即隐藏底部 TabBar，退回根列表时恢复
    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        onTabBarVisibilityChanged(viewController === rootHostingController)
    }

    /// 页面切换完成（含侧滑返回取消）后记下最上层聊天页的会话，并清理已退出导航栈的失效缓存控制器
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        onTabBarVisibilityChanged(viewController === rootHostingController)
        let visible = navigationController.viewControllers.compactMap { $0 as? ChatViewController }.last?.ref
        if state.visibleConversation != visible { state.visibleConversation = visible }
        pruneStaleCachedControllers()
    }
}
