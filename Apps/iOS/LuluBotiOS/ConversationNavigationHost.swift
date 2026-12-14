import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// iOS 端原生导航容器：用 `UINavigationController` 承接原生推入动画与侧滑返回，
/// 并复用与 Mac 同构的 `ConversationMountPool`（LRU 容量 6）在空闲时预挂载顶部会话的 `ChatViewController`，
/// 点击列表行直接推入已排版就绪的控制器，做到首帧零阻塞跟手
struct ConversationNavigationHost: UIViewControllerRepresentable {
    let state: MobileState
    let session: EngineSession
    let models: ConversationModels
    let railIds: [String]
    let hasLoadedSnapshot: Bool
    let dynamicTypeSize: DynamicTypeSize

    func makeUIViewController(context: Context) -> ConversationStackContainerController {
        ConversationStackContainerController(
            state: state,
            session: session,
            models: models,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    func updateUIViewController(_ controller: ConversationStackContainerController, context: Context) {
        controller.sync(
            state: state,
            session: session,
            models: models,
            railIds: railIds,
            hasLoadedSnapshot: hasLoadedSnapshot,
            dynamicTypeSize: dynamicTypeSize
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
    private var session: EngineSession
    private var models: ConversationModels
    private var dynamicTypeSize: DynamicTypeSize
    private var railIds: [String] = []
    private var hasLoadedSnapshot = false

    /// 与 Mac 主窗口共用的 LRU 会话保活池
    private var mountPool = ConversationMountPool()
    /// 按会话 ID 缓存的已预热 `ChatViewController`
    private var cachedControllers: [String: ChatViewController] = [:]
    /// 空闲预挂载任务
    private var prewarmTask: Task<Void, Never>?

    /// 隐藏在导航控制器底层的预挂载容器（仅在单次预热排版期间短暂挂载，完成后即隐藏避免 Liquid Glass 后台合成开销）
    private let stagingView = UIView()
    private let navController = UINavigationController()
    private var rootHostingController: UIHostingController<AnyView>!

    init(
        state: MobileState,
        session: EngineSession,
        models: ConversationModels,
        dynamicTypeSize: DynamicTypeSize
    ) {
        self.state = state
        self.session = session
        self.models = models
        self.dynamicTypeSize = dynamicTypeSize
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
        session: EngineSession,
        models: ConversationModels,
        railIds: [String],
        hasLoadedSnapshot: Bool,
        dynamicTypeSize: DynamicTypeSize
    ) {
        let sessionChanged = self.session !== session || self.models !== models
        let typeSizeChanged = self.dynamicTypeSize != dynamicTypeSize
        self.state = state
        self.session = session
        self.models = models
        self.dynamicTypeSize = dynamicTypeSize
        self.railIds = railIds
        self.hasLoadedSnapshot = hasLoadedSnapshot

        if sessionChanged {
            navController.popToRootViewController(animated: false)
            clearAllCachedControllers()
            rootHostingController?.rootView = makeRootView()
        } else if typeSizeChanged {
            rootHostingController?.rootView = makeRootView()
            for vc in cachedControllers.values where isInNavigationStack(vc) {
                vc.updateDynamicTypeSize(dynamicTypeSize)
            }
            evictInactiveControllers()
        }

        // 清理已删除会话的缓存控制器
        let removed = mountPool.prune(keeping: Set(railIds))
        for id in removed {
            if let vc = cachedControllers[id], !isInNavigationStack(vc) {
                detachFromStaging(vc)
                cachedControllers.removeValue(forKey: id)
            }
        }

        if hasLoadedSnapshot {
            scheduleIdlePrewarmIfNeeded()
        }
    }

    /// 推入指定会话：命中预热池时直接复用已排版好的控制器，零重建开销
    func pushConversation(_ id: String, resetToRoot: Bool = false, animated: Bool = true) {
        let vc = controller(for: id)
        detachFromStaging(vc)
        if stagingView.subviews.isEmpty {
            stagingView.isHidden = true
        }
        vc.setPrewarming(false)

        let evicted = mountPool.touch(id)
        for oldId in evicted where oldId != id {
            if let oldVC = cachedControllers[oldId], !isInNavigationStack(oldVC) {
                detachFromStaging(oldVC)
                cachedControllers.removeValue(forKey: oldId)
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
        let pendingId = withObservationTracking {
            NavigationRequest.shared.conversationId
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.startObservingNavigationRequest()
            }
        }
        guard let id = pendingId else { return }
        NavigationRequest.shared.conversationId = nil
        pushConversation(id, resetToRoot: true, animated: view.window != nil)
    }

    /// 推入会话详情页（点击顶栏头像胶囊）
    private func pushDetail(for conversationId: String) {
        let detail = ConversationDetailView(session: session, conversationId: conversationId)
            .dynamicTypeSize(dynamicTypeSize)
        let vc = UIHostingController(rootView: AnyView(detail))
        vc.navigationItem.largeTitleDisplayMode = .never
        navController.pushViewController(vc, animated: true)
    }

    private func makeRootView() -> AnyView {
        AnyView(
            BotListView(
                state: state,
                session: session,
                onSelectConversation: { [weak self] id in
                    self?.pushConversation(id)
                },
                onOpenConversationFromRoot: { [weak self] id in
                    self?.pushConversation(id, resetToRoot: true)
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func controller(for id: String) -> ChatViewController {
        if let existing = cachedControllers[id] {
            existing.updateDynamicTypeSize(dynamicTypeSize)
            return existing
        }
        let vc = ChatViewController(
            session: session,
            models: models,
            conversationId: id,
            dynamicTypeSize: dynamicTypeSize,
            onOpenDetail: { [weak self] in self?.pushDetail(for: id) }
        )
        cachedControllers[id] = vc
        return vc
    }

    /// 快照就绪后按侧栏顺序空闲预挂载未挂载的顶部会话，与 Mac 端共用 `ConversationMountPool` 节拍
    private func scheduleIdlePrewarmIfNeeded() {
        guard prewarmTask == nil,
              mountPool.nextPrewarmCandidate(from: railIds) != nil else { return }
        prewarmTask = Task { @MainActor [weak self] in
            defer { self?.prewarmTask = nil }
            try? await Task.sleep(for: ConversationMountPool.prewarmInitialDelay)
            while !Task.isCancelled, let self {
                guard self.hasLoadedSnapshot,
                      let nextId = self.mountPool.nextPrewarmCandidate(from: self.railIds) else { break }
                // 用户正在浏览聊天页或宿主视图尚未完成初次布局时不抢主线程
                if self.navController.viewControllers.count > 1 || self.stagingView.bounds.width <= 0 {
                    try? await Task.sleep(for: ConversationMountPool.prewarmStepInterval)
                    continue
                }
                await self.prewarmController(for: nextId)
                try? await Task.sleep(for: ConversationMountPool.prewarmStepInterval)
            }
        }
    }

    private func prewarmController(for id: String) async {
        guard cachedControllers[id] == nil else {
            mountPool.recordPrewarmed(id)
            return
        }
        let vc = controller(for: id)
        mountPool.recordPrewarmed(id)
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
        let activeIds = Set(cachedControllers.compactMap { id, vc in
            isInNavigationStack(vc) ? id : nil
        })
        let evicted = mountPool.evictAll(except: activeIds)
        for id in evicted {
            if let vc = cachedControllers.removeValue(forKey: id) {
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
    /// 页面切换完成（含侧滑返回取消）后记下最上层聊天页的会话
    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        let visible = navigationController.viewControllers.compactMap { $0 as? ChatViewController }.last?.conversationId
        if state.visibleConversationId != visible { state.visibleConversationId = visible }
    }
}
