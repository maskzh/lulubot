import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 顶层 `@` 候选浮层透传容器：仅拦截命中弹窗实体区域的触摸，透明外部一律透传给输入框、聊天列表与导航栏
final class MentionOverlayPassthroughView: UIView {
    /// 可交互最小不透明度阈值
    private static let minInteractiveAlpha: CGFloat = 0.01

    /// 实际承载弹窗内容的子视图
    weak var contentView: UIView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > Self.minInteractiveAlpha, let contentView, !contentView.isHidden else {
            return nil
        }
        let localPoint = convert(point, to: contentView)
        guard contentView.bounds.contains(localPoint) else { return nil }
        return contentView.hitTest(localPoint, with: event)
    }
}

/// 顶层 `@` 候选浮层的共享布局约束模型（隔离给独立的 `UIHostingController` 订阅）
@MainActor
@Observable
private final class ChatMentionOverlayModel {
    var isPresented = false
    var maxWidth: CGFloat = DS.Layout.mentionMenuWidth
    var maxHeight: CGFloat = DS.Layout.mentionMenuMaxHeight
}

/// 顶层 `@` 候选弹窗内容视图
private struct ChatMentionOverlayView: View {
    let session: EngineSession
    let menu: MentionMenuModel
    let overlayModel: ChatMentionOverlayModel
    let onMeasuredSize: (CGSize) -> Void

    var body: some View {
        if overlayModel.isPresented {
            MentionMenuView(model: menu, maxHeight: overlayModel.maxHeight)
                .frame(maxWidth: overlayModel.maxWidth, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                // 透传当前连接的远程文件管理器，确保远程 Bot 自定义头像正常加载
                .environment(\.remoteFiles, session.remoteFiles)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { onMeasuredSize($0) }
        }
    }
}

/// iOS 聊天页 `@` 提及候选弹窗顶层挂载控制器：
/// - 将弹窗承载在高于 `UINavigationBar` 的顶层容器（优先 `navigationController?.parent?.view`，回退 `navigationController?.view`），
///   彻底避免向上展开时被 `<` 返回按钮、标题胶囊与 `...` 菜单遮挡；
/// - 紧贴底部输入栏顶缘向上弹出，最大高度严格避让顶部状态栏 / 灵动岛安全区；
/// - 页面退出、后台预热、键盘升降、屏幕旋转或阻断卡片出现时同步更新位置或彻底摘除，零残留。
@MainActor
final class ChatMentionOverlayController {
    /// 布局 frame 同步容差，避免微小浮点抖动引发多余重排
    private static let frameUpdateTolerance: CGFloat = 0.5

    private let session: EngineSession
    private let conversationId: String
    private let focusBridge: ChatComposerFocusBridge
    private var dynamicTypeSize: DynamicTypeSize

    private weak var owner: UIViewController?
    private weak var dockView: UIView?
    private weak var attachedHostController: UIViewController?

    private let overlayModel = ChatMentionOverlayModel()
    /// `@` 菜单状态模型（候选、分组与选中项；触控面板不默认高亮首项）
    private let menuModel = MentionMenuModel(selectsFirstItem: false)
    private let containerView = MentionOverlayPassthroughView()
    private var contentHost: UIHostingController<AnyView>?

    private var lastPlacement: MentionOverlayLayout.Placement?
    private var measuredContentSize: CGSize = .zero
    private var isVisibleOnScreen = false
    private var isPrewarming = false
    private var isObserving = false

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    init(
        session: EngineSession,
        conversationId: String,
        focusBridge: ChatComposerFocusBridge,
        dynamicTypeSize: DynamicTypeSize
    ) {
        self.session = session
        self.conversationId = conversationId
        self.focusBridge = focusBridge
        self.dynamicTypeSize = dynamicTypeSize
        containerView.backgroundColor = .clear
        containerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        menuModel.onSelect = { [weak self] item in
            self?.insertMention(item)
        }
    }

    /// 选中候选项：优先由编辑器在光标处精准替换（含 IME 组字区），编辑器不可用时退回草稿尾部替换
    private func insertMention(_ item: MentionItem) {
        guard !item.isDisabled else { return }
        let token = InlineToken.fromMention(item)
        if !focusBridge.mentionEditor.insert(token) {
            drafts.insertInlineToken(token, replacingActiveQuery: true, for: conversationId)
        }
        focusBridge.requestFocus()
    }

    /// 绑定所属聊天页与底部输入栏视图并启动状态监听
    func attachOwner(_ owner: UIViewController, dockView: UIView) {
        self.owner = owner
        self.dockView = dockView
        startObserving()
        syncPresentation()
    }

    /// 同步页面屏幕可见性（`viewWillDisappear` 立即彻底摘除，`viewDidAppear` 按需恢复）
    func setVisibleOnScreen(_ visible: Bool) {
        isVisibleOnScreen = visible
        if !visible {
            detach()
        } else {
            syncPresentation()
        }
    }

    /// 同步预热状态（后台预挂载期间绝不挂载顶层浮层）
    func setPrewarming(_ prewarming: Bool) {
        isPrewarming = prewarming
        if prewarming {
            detach()
        } else {
            syncPresentation()
        }
    }

    /// 聊天页弹出模态选择器/预览页前主动收起，避免模态页下方残留浮层
    func dismissForModalPresentation() {
        detach()
    }

    /// 系统动态字号变更时刷新浮层字体环境
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        contentHost?.rootView = makeRootView()
    }

    /// 在 `viewDidLayoutSubviews` / 键盘动画 / 屏幕旋转事务内同步更新浮层位置与最大高度
    func updateLayout() {
        syncPresentation()
    }

    /// 控制器销毁前停止监听并彻底清理顶层视图与子控制器
    func teardown() {
        isObserving = false
        detach()
        contentHost = nil
    }

    // MARK: - 状态监听与显隐同步

    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        observeStateChange()
    }

    private func observeStateChange() {
        guard isObserving else { return }
        withObservationTracking {
            let isFocused = focusBridge.isFocused
            let hasActiveQuery = drafts.activeMentionQuery(for: conversationId) != nil
            // 仅在输入框聚焦且存在活跃 `@` 查询时才订阅目标、阻断态与目录版本，避免平时思考态高频刷新唤醒观察器
            if isFocused && hasActiveQuery {
                if let target = mirror.target(for: conversationId) {
                    _ = ChatDockBlockingState.isCovered(mirror: mirror, target: target)
                    _ = mirror.mentionCatalog(for: target)
                }
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.syncPresentation()
                self.observeStateChange()
            }
        }
    }

    func syncPresentation() {
        guard let owner, let dockView else {
            detach()
            return
        }

        let target = mirror.target(for: conversationId)
        let activeQuery = drafts.activeMentionQuery(for: conversationId)
        let isCovered = target.map { ChatDockBlockingState.isCovered(mirror: mirror, target: $0) } ?? false
        let shouldPresent = MentionOverlayLayout.shouldPresent(
            hasTarget: target != nil,
            isVisibleOnScreen: isVisibleOnScreen && !dockView.isHidden,
            isPrewarming: isPrewarming,
            isComposerFocused: focusBridge.isFocused,
            hasActiveMentionQuery: activeQuery != nil,
            isCoveredByBlockingPrompt: isCovered
        )

        guard shouldPresent, let target, let activeQuery else {
            detach()
            return
        }

        // 面板内容由常驻模型驱动，仅在候选实际变化时更新
        menuModel.update(
            items: MentionParser.filter(mirror.mentionCatalog(for: target), query: activeQuery.query),
            bots: mirror.bots
        )

        let hostController = resolveHostController(for: owner)
        guard let hostView = hostController.view,
              hostView.window != nil,
              dockView.window != nil,
              hostView.bounds.height > 0,
              dockView.bounds.height > 0 else {
            detach()
            return
        }

        let safeInsets = effectiveSafeAreaInsets(for: hostView)
        let dockFrameInHost = dockView.convert(dockView.bounds, to: hostView)
        let placement = MentionOverlayLayout.placement(
            containerBounds: hostView.bounds,
            safeAreaTop: safeInsets.top,
            safeAreaLeading: safeInsets.left,
            safeAreaTrailing: safeInsets.right,
            dockFrame: dockFrameInHost
        )

        guard placement.canDisplay else {
            detach()
            return
        }

        attachIfNeeded(to: hostController, hostView: hostView)
        hostView.bringSubviewToFront(containerView)

        if !framesApproximatelyEqual(containerView.frame, hostView.bounds) {
            containerView.frame = hostView.bounds
        }

        lastPlacement = placement
        if abs(overlayModel.maxWidth - placement.maxWidth) > Self.frameUpdateTolerance {
            overlayModel.maxWidth = placement.maxWidth
        }
        if abs(overlayModel.maxHeight - placement.maxHeight) > Self.frameUpdateTolerance {
            overlayModel.maxHeight = placement.maxHeight
        }
        if !overlayModel.isPresented {
            overlayModel.isPresented = true
        }

        let fallbackHeight: CGFloat
        if measuredContentSize.height > 0 {
            fallbackHeight = measuredContentSize.height
        } else {
            fallbackHeight = MentionMenuView.estimatedHeight(
                for: menuModel.items,
                maxHeight: placement.maxHeight
            )
        }
        applyContentFrame(placement: placement, fallbackHeight: fallbackHeight)
    }

    // MARK: - 宿主挂载与坐标计算

    private func resolveHostController(for owner: UIViewController) -> UIViewController {
        // 优先挂在 UINavigationController 的父容器（ConversationStackContainerController）：
        // 永久位于整个 UINavigationController（含 UINavigationBar）之上，不会被导航栏内部重排压回下方
        if let navParent = owner.navigationController?.parent {
            return navParent
        }
        if let nav = owner.navigationController {
            return nav
        }
        return owner
    }

    private func effectiveSafeAreaInsets(for hostView: UIView) -> UIEdgeInsets {
        var insets = hostView.safeAreaInsets
        // 根容器可能因 SwiftUI .ignoresSafeArea() 被抹平 safeAreaInsets，兜底从 window 换算真实状态栏与横向刘海安全区
        if let window = hostView.window {
            let windowSafe = window.safeAreaInsets
            let topFromWindow = window.convert(CGPoint(x: 0, y: windowSafe.top), to: hostView).y
            let leftFromWindow = window.convert(CGPoint(x: windowSafe.left, y: 0), to: hostView).x
            let rightEdgeInHost = window.convert(CGPoint(x: window.bounds.maxX - windowSafe.right, y: 0), to: hostView).x
            let rightFromWindow = hostView.bounds.maxX - rightEdgeInHost
            insets.top = max(insets.top, topFromWindow, 0)
            insets.left = max(insets.left, leftFromWindow, 0)
            insets.right = max(insets.right, rightFromWindow, 0)
        }
        return insets
    }

    private func attachIfNeeded(to hostController: UIViewController, hostView: UIView) {
        let host = ensureContentHost()
        if attachedHostController === hostController, containerView.superview === hostView {
            return
        }

        detachFromCurrentHost()

        containerView.frame = hostView.bounds
        containerView.contentView = host.view
        hostController.addChild(host)
        containerView.addSubview(host.view)
        hostView.addSubview(containerView)
        host.didMove(toParent: hostController)
        attachedHostController = hostController
    }

    private func ensureContentHost() -> UIHostingController<AnyView> {
        if let contentHost {
            return contentHost
        }
        let host = UIHostingController(rootView: makeRootView())
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        contentHost = host
        return host
    }

    private func makeRootView() -> AnyView {
        AnyView(
            ChatMentionOverlayView(
                session: session,
                menu: menuModel,
                overlayModel: overlayModel,
                onMeasuredSize: { [weak self] size in
                    self?.handleMeasuredSize(size)
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func handleMeasuredSize(_ size: CGSize) {
        guard size.height > 0 else { return }
        measuredContentSize = size
        guard let placement = lastPlacement, overlayModel.isPresented else { return }
        applyContentFrame(placement: placement, fallbackHeight: size.height)
    }

    private func applyContentFrame(placement: MentionOverlayLayout.Placement, fallbackHeight: CGFloat) {
        guard let contentView = contentHost?.view else { return }
        let size = measuredContentSize.height > 0
            ? measuredContentSize
            : CGSize(width: placement.maxWidth, height: fallbackHeight)
        let targetFrame = placement.contentFrame(measuredSize: size)
        guard !framesApproximatelyEqual(contentView.frame, targetFrame) else { return }
        contentView.frame = targetFrame
        contentView.setNeedsLayout()
        contentView.layoutIfNeeded()
    }

    private func detach() {
        overlayModel.isPresented = false
        menuModel.clear()
        lastPlacement = nil
        measuredContentSize = .zero
        detachFromCurrentHost()
    }

    private func detachFromCurrentHost() {
        if let contentHost, contentHost.parent != nil {
            contentHost.willMove(toParent: nil)
            contentHost.view.removeFromSuperview()
            contentHost.removeFromParent()
        }
        containerView.contentView = nil
        containerView.removeFromSuperview()
        attachedHostController = nil
    }

    private func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= Self.frameUpdateTolerance
            && abs(lhs.origin.y - rhs.origin.y) <= Self.frameUpdateTolerance
            && abs(lhs.size.width - rhs.size.width) <= Self.frameUpdateTolerance
            && abs(lhs.size.height - rhs.size.height) <= Self.frameUpdateTolerance
    }
}
