import LuluBotCore
import LuluBotDesign
import UIKit

/// iOS 对话流单一滚动控制器：
/// - 与 Mac 共用 `TranscriptScrollEngine` / `TranscriptScrollGeometry` / `ReplyScrollPolicy`
/// - 直控 `UICollectionView` 偏移与无过冲 `UIViewPropertyAnimator`，触屏即停，无任何延时补滚任务
@MainActor
final class ChatTranscriptScrollDriver: NSObject, UICollectionViewDelegateFlowLayout {
    /// 平滑滚动动画时长（秒，与 Mac `TranscriptSmoothScroller` 一致）
    private static let smoothScrollDuration: TimeInterval = 0.28
    /// 快启缓停无过冲贝塞尔曲线控制点（与 Mac `TranscriptSmoothScroller` 一致）
    private static let scrollControlPoint1 = CGPoint(x: 0.22, y: 1.0)
    private static let scrollControlPoint2 = CGPoint(x: 0.36, y: 1.0)

    let scrollAwayState = ChatScrollAwayState()
    /// 单元格移出可见区域进入复用池前的回调（用于兜底复位右滑 transform）
    var onCellDidEndDisplaying: ((UICollectionViewCell) -> Void)?
    /// 长按回复的上下文菜单配置（列表代理只有一个，由列表控制器提供）
    var cellMenuConfiguration: ((UICollectionView, [IndexPath], CGPoint) -> UIContextMenuConfiguration?)?
    /// 上下文菜单高亮 / 收起时的预览（由列表控制器返回透明占位预览）
    var cellMenuPreview: ((UIContextMenuConfiguration) -> UITargetedPreview?)?
    /// 每行的精确尺寸（列表代理只有一个，由滚动控制器转交给列表控制器）
    var itemSize: (IndexPath) -> CGSize = { _ in .zero }
    /// 越过底部继续上拉的距离（pt，含拖动与回弹阶段实时上报）与当前是否在拖动
    var onBottomOverscroll: ((_ distance: CGFloat, _ isDragging: Bool) -> Void)?
    /// 松手瞬间的越界距离（pt）与本次松手是否已满足触发阈值（供提示平滑淡出）
    var onBottomOverscrollReleased: ((_ distance: CGFloat, _ willTrigger: Bool) -> Void)?
    /// 上拉清空上下文真正落地的时机（回弹减速结束后触发，避免与弹性回弹冲突）
    var onPullToClearContextTriggered: (() -> Void)?

    private weak var collectionView: UICollectionView?
    private let resolveIndexPath: (String) -> IndexPath?

    private var engine = TranscriptScrollEngine()
    private var scrollAnimator: UIViewPropertyAnimator?
    private var activeTargetY: CGFloat?
    private var activeReplyRowIds: [String] = []
    private var isAdjustingBottomInset = false
    private var hasSettledInitialBottom = false
    private var lastTotalBottomInset: CGFloat = 0
    /// 最近一次收到的底部遮挡总高度（含底部安全区），安全区异步变化时据此重算 contentInset.bottom
    private var lastBottomOverlayHeight: CGFloat?
    /// 松手瞬间记录的底部越界距离，供 didEndDragging 结合 willDecelerate 决策
    private var lastReleaseOverscroll: CGFloat = 0
    /// 已达阈值、等待回弹减速完成后再执行的清空上下文触发标记
    private var pendingPullToClearContext = false
    /// 回弹/减速期间暂缓的自动跟底请求（记录是否需要动画）
    private var pendingFollowBottomAnimated: Bool?

    init(resolveIndexPath: @escaping (String) -> IndexPath?) {
        self.resolveIndexPath = resolveIndexPath
    }

    func attach(_ collectionView: UICollectionView) {
        self.collectionView = collectionView
        collectionView.delegate = self
    }

    var hasAppeared: Bool { engine.hasAppeared }
    /// 当前是否处于底部阅读态（未翻看历史且未远离底部）
    var isPinnedToBottom: Bool { shouldFollowOnViewportShrink() }

    func handleDidAppear() {
        guard let collectionView else { return }
        if !engine.hasAppeared {
            collectionView.layoutIfNeeded()
            scrollToBottomImmediate()
            engine.markAppeared()
        }
        syncScrollGeometryToEngine()
    }

    func handleLayoutSubviews() {
        guard let collectionView else { return }
        if let lastBottomOverlayHeight {
            updateBottomOverlayHeight(lastBottomOverlayHeight)
        }
        engine.updateContainerHeight(collectionView.bounds.height)
        if !hasSettledInitialBottom, !collectionView.isTracking, !collectionView.isDragging, collectionView.bounds.height > 0 {
            // 列表自身的布局在外层之后才跑，首次进入时内容高度还是 0：先排好再贴底，保证第一帧就在底部
            collectionView.layoutIfNeeded()
            scrollToBottomImmediate()
        }
    }

    /// 列表安全区异步变化时（如预热视图首次推入导航栈、横竖屏切换），重新扣减 safeAreaInsets.bottom，
    /// 避免 contentInset.bottom 与新安全区叠加出多余的底部留白
    func handleSafeAreaInsetsDidChange() {
        guard let lastBottomOverlayHeight else { return }
        updateBottomOverlayHeight(lastBottomOverlayHeight)
    }

    func handlePrewarmFinished() {
        guard let collectionView, !hasSettledInitialBottom else { return }
        collectionView.layoutIfNeeded()
        scrollToBottomImmediate()
    }

    /// 底部停靠栏（含键盘）占据高度变化时，在当前 UIKit 动画/布局事务内单一路径同步 `contentInset.bottom` 与贴底偏移
    func updateBottomOverlayHeight(_ overlayHeightFromBottom: CGFloat) {
        lastBottomOverlayHeight = overlayHeightFromBottom
        guard let collectionView else { return }
        let safeBottom = collectionView.safeAreaInsets.bottom
        let desiredContentInsetBottom = max(0, overlayHeightFromBottom - safeBottom)
        let newTotalBottomInset = safeBottom + desiredContentInsetBottom
        let delta = newTotalBottomInset - lastTotalBottomInset

        let insetChanged = abs(collectionView.contentInset.bottom - desiredContentInsetBottom) > 0.5
        guard insetChanged || abs(delta) > 0.5 else { return }

        let wasFollowing = shouldFollowOnViewportShrink()
        let oldOffsetY = collectionView.contentOffset.y

        isAdjustingBottomInset = true
        defer { isAdjustingBottomInset = false }

        collectionView.contentInset.bottom = desiredContentInsetBottom
        collectionView.verticalScrollIndicatorInsets.bottom = desiredContentInsetBottom
        lastTotalBottomInset = newTotalBottomInset

        guard collectionView.bounds.height > 0, !collectionView.isDragging else { return }
        let metrics = currentMetrics(of: collectionView)
        if let targetY = TranscriptScrollGeometry.offsetForBottomInsetChange(
            currentY: oldOffsetY,
            deltaBottomInset: delta,
            isFollowingBottom: wasFollowing,
            metrics: metrics
        ), abs(targetY - collectionView.contentOffset.y) > 0.5 {
            stopActiveAnimation(preserveVisiblePosition: false)
            collectionView.contentOffset.y = targetY
        }
    }

    /// 尾部思考/子代理卡片新增或动态字号变化导致内容增高时，仅在原本贴底的前提下跟进到底部
    func followBottomAfterContentGrowth(animated: Bool) {
        guard let collectionView, engine.hasAppeared else { return }
        switch PullToClearContext.followBottomDecision(
            isTracking: collectionView.isTracking,
            isDragging: collectionView.isDragging,
            isDecelerating: collectionView.isDecelerating,
            bottomOverscroll: Double(Self.bottomOverscroll(of: collectionView)),
            hasPendingTrigger: pendingPullToClearContext
        ) {
        case .skip:
            return
        case .deferUntilBounceEnds:
            pendingFollowBottomAnimated = (pendingFollowBottomAnimated ?? false) || animated
            return
        case .performNow:
            break
        }
        collectionView.layoutIfNeeded()
        if animated {
            let action = engine.beginFollowingBottom()
            activeReplyRowIds = []
            syncScrollAway()
            perform(action)
        } else {
            scrollToBottomImmediate()
        }
    }

    /// 发消息、插话、点重试或点「回到底部」：平滑滚到底部（绝不越界过冲）
    func scrollToBottom(interruptMomentum: Bool) {
        guard let collectionView else { return }
        hasSettledInitialBottom = true
        if interruptMomentum, collectionView.isDecelerating {
            collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        }
        collectionView.layoutIfNeeded()
        let action = engine.beginFollowingBottom()
        activeReplyRowIds = []
        syncScrollAway()
        perform(action)
    }

    /// 新回复预编译完成到达：短回复贴底，长回复对齐回复首行，翻看历史时不打扰
    func handleArrivedReply(_ replyId: String, rowIds: [String]) {
        guard let collectionView, engine.hasAppeared, !rowIds.isEmpty, engine.beginArrivedReply(replyId) else { return }
        hasSettledInitialBottom = true
        activeReplyRowIds = rowIds
        collectionView.layoutIfNeeded()
        let heights: [CGFloat?] = rowIds.map { id in
            guard let indexPath = resolveIndexPath(id) else { return nil }
            return collectionView.layoutAttributesForItem(at: indexPath)?.frame.height
        }
        let action = engine.resolveReplyScroll(replyId: replyId, rowHeights: heights, realignIfSameTarget: false)
        syncScrollAway()
        perform(action)
    }

    /// 显式跳到指定行并居中展示
    func jumpToRow(_ rowId: String) {
        hasSettledInitialBottom = true
        let action = engine.beginJumpToRow(rowId)
        activeReplyRowIds = []
        syncScrollAway()
        perform(action)
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        hasSettledInitialBottom = true
        lastReleaseOverscroll = 0
        pendingPullToClearContext = false
        pendingFollowBottomAnimated = nil
        stopActiveAnimation(preserveVisiblePosition: true)
        activeReplyRowIds = []
        engine.beginUserLiveScroll()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        onBottomOverscroll?(Self.bottomOverscroll(of: scrollView), scrollView.isDragging)
        guard !isAdjustingBottomInset else { return }
        syncScrollGeometryToEngine()
    }

    func scrollViewWillEndDragging(
        _ scrollView: UIScrollView,
        withVelocity velocity: CGPoint,
        targetContentOffset: UnsafeMutablePointer<CGPoint>
    ) {
        let overscroll = Self.bottomOverscroll(of: scrollView)
        lastReleaseOverscroll = overscroll
        let willTrigger = PullToClearContext.shouldTrigger(overscroll: Double(overscroll))
        if willTrigger {
            pendingPullToClearContext = true
        }
        onBottomOverscrollReleased?(overscroll, willTrigger)
    }

    /// 越过底部继续上拉的距离
    private static func bottomOverscroll(of scrollView: UIScrollView) -> CGFloat {
        CGFloat(PullToClearContext.overscroll(
            offsetY: scrollView.contentOffset.y,
            viewportHeight: scrollView.bounds.height,
            contentHeight: scrollView.contentSize.height,
            insetTop: scrollView.adjustedContentInset.top,
            insetBottom: scrollView.adjustedContentInset.bottom
        ))
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        let overscroll = lastReleaseOverscroll
        lastReleaseOverscroll = 0
        let outcome = PullToClearContext.releaseOutcome(overscroll: Double(overscroll), willDecelerate: decelerate)
        switch outcome {
        case .cancelled:
            pendingPullToClearContext = false
        case .deferUntilBounceEnds:
            pendingPullToClearContext = true
        case .triggerNow:
            pendingPullToClearContext = false
            pendingFollowBottomAnimated = nil
            engine.endUserLiveScroll()
            syncScrollGeometryToEngine()
            onPullToClearContextTriggered?()
            return
        }
        if !decelerate {
            engine.endUserLiveScroll()
            syncScrollGeometryToEngine()
            flushPendingFollowBottomIfNeeded()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        engine.endUserLiveScroll()
        syncScrollGeometryToEngine()
        if pendingPullToClearContext {
            pendingPullToClearContext = false
            pendingFollowBottomAnimated = nil
            onPullToClearContextTriggered?()
            return
        }
        flushPendingFollowBottomIfNeeded()
    }

    private func flushPendingFollowBottomIfNeeded() {
        guard let animated = pendingFollowBottomAnimated else { return }
        pendingFollowBottomAnimated = nil
        guard isPinnedToBottom else { return }
        followBottomAfterContentGrowth(animated: animated)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        didEndDisplaying cell: UICollectionViewCell,
        forItemAt indexPath: IndexPath
    ) {
        onCellDidEndDisplaying?(cell)
    }

    func collectionView(
        _ collectionView: UICollectionView,
        contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        cellMenuConfiguration?(collectionView, indexPaths, point)
    }

    func collectionView(
        _: UICollectionView,
        contextMenuConfiguration configuration: UIContextMenuConfiguration,
        highlightPreviewForItemAt _: IndexPath
    ) -> UITargetedPreview? {
        cellMenuPreview?(configuration)
    }

    func collectionView(
        _: UICollectionView,
        contextMenuConfiguration configuration: UIContextMenuConfiguration,
        dismissalPreviewForItemAt _: IndexPath
    ) -> UITargetedPreview? {
        cellMenuPreview?(configuration)
    }

    func collectionView(_: UICollectionView, layout _: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
        itemSize(indexPath)
    }

    // MARK: - 内部几何与动画执行

    private func syncScrollGeometryToEngine() {
        guard let collectionView else { return }
        let inset = collectionView.adjustedContentInset
        let bounds = collectionView.bounds
        let visibleHeight = max(0, bounds.height - inset.top - inset.bottom)
        let visibleMinY = collectionView.contentOffset.y + inset.top
        let snapshot = ScrollGeometrySnapshot(
            contentHeight: collectionView.contentSize.height,
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMinY + visibleHeight,
            visibleHeight: visibleHeight,
            scrollViewportHeight: visibleHeight
        )
        let action = engine.handleScrollGeometry(snapshot)
        syncScrollAway()
        if action != .none {
            perform(action)
        }
    }

    private func shouldFollowOnViewportShrink() -> Bool {
        if case .followingBottom = engine.mode { return true }
        return !engine.isUserReadingHistory && !engine.isAwayFromBottom
    }

    private func currentMetrics(of collectionView: UICollectionView) -> ScrollViewportMetrics {
        let inset = collectionView.adjustedContentInset
        return ScrollViewportMetrics(
            documentHeight: collectionView.contentSize.height,
            clipHeight: collectionView.bounds.height,
            insetTop: inset.top,
            insetBottom: inset.bottom,
            isFlipped: true
        )
    }

    private func scrollToBottomImmediate() {
        guard let collectionView else { return }
        // 数据回填后行高与 contentSize 需下一次布局才落定：先排好再算底部目标，避免按旧高度滚动
        collectionView.layoutIfNeeded()
        guard let targetY = TranscriptScrollGeometry.bottomOriginY(for: currentMetrics(of: collectionView)) else { return }
        stopActiveAnimation(preserveVisiblePosition: false)
        if abs(collectionView.contentOffset.y - targetY) > TranscriptScrollGeometry.defaultTargetTolerance {
            collectionView.contentOffset.y = targetY
        }
        syncScrollGeometryToEngine()
    }

    private func perform(_ action: TranscriptScrollAction) {
        guard let collectionView else { return }
        let metrics = currentMetrics(of: collectionView)
        switch action {
        case .none:
            return

        case .toBottom(let animated):
            guard let targetY = TranscriptScrollGeometry.bottomOriginY(for: metrics) else { return }
            animateScroll(in: collectionView, toY: targetY, animated: animated)

        case .toReplyTop(_, let animated):
            guard let firstRowId = activeReplyRowIds.first,
                  let indexPath = resolveIndexPath(firstRowId) else { return }
            if let rect = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
               let targetY = TranscriptScrollGeometry.rowTopOriginY(
                   rowMinY: rect.minY,
                   rowMaxY: rect.maxY,
                   metrics: metrics,
                   topMargin: DS.Spacing.md
               ) {
                animateScroll(in: collectionView, toY: targetY, animated: animated)
            } else {
                stopActiveAnimation(preserveVisiblePosition: false)
                collectionView.scrollToItem(at: indexPath, at: .top, animated: animated)
            }

        case .toRowCenter(let rowId, let animated):
            guard let indexPath = resolveIndexPath(rowId) else { return }
            if let rect = collectionView.layoutAttributesForItem(at: indexPath)?.frame,
               let targetY = TranscriptScrollGeometry.rowCenterOriginY(
                   rowMinY: rect.minY,
                   rowMaxY: rect.maxY,
                   metrics: metrics
               ) {
                animateScroll(in: collectionView, toY: targetY, animated: animated)
            } else {
                stopActiveAnimation(preserveVisiblePosition: false)
                collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: animated)
            }
        }
    }

    private func animateScroll(in collectionView: UICollectionView, toY targetY: CGFloat, animated: Bool) {
        let currentY = collectionView.contentOffset.y
        let shouldAnimate = animated && !UIAccessibility.isReduceMotionEnabled

        if !shouldAnimate {
            stopActiveAnimation(preserveVisiblePosition: false)
            if abs(currentY - targetY) > TranscriptScrollGeometry.defaultTargetTolerance {
                collectionView.contentOffset.y = targetY
            }
            engine.endFollowWindow()
            activeReplyRowIds = []
            syncScrollAway()
            return
        }

        if TranscriptScrollGeometry.shouldSkipAnimation(
            currentY: currentY,
            targetY: targetY,
            activeTargetY: activeTargetY
        ) {
            return
        }

        stopActiveAnimation(preserveVisiblePosition: true)
        activeTargetY = targetY

        let animator = UIViewPropertyAnimator(
            duration: Self.smoothScrollDuration,
            controlPoint1: Self.scrollControlPoint1,
            controlPoint2: Self.scrollControlPoint2
        ) { [weak collectionView] in
            collectionView?.contentOffset.y = targetY
        }
        animator.isInterruptible = true
        animator.addCompletion { [weak self] position in
            guard let self, self.scrollAnimator === animator else { return }
            self.scrollAnimator = nil
            self.activeTargetY = nil
            if position == .end {
                self.engine.endFollowWindow()
                self.activeReplyRowIds = []
                self.syncScrollGeometryToEngine()
            }
        }
        scrollAnimator = animator
        animator.startAnimation()
    }

    private func stopActiveAnimation(preserveVisiblePosition: Bool) {
        guard let animator = scrollAnimator, let collectionView else { return }
        scrollAnimator = nil
        activeTargetY = nil
        let visibleY = collectionView.layer.presentation()?.bounds.origin.y ?? collectionView.contentOffset.y
        animator.stopAnimation(true)
        if preserveVisiblePosition,
           let clamped = TranscriptScrollGeometry.clampOriginY(visibleY, for: currentMetrics(of: collectionView)) {
            collectionView.contentOffset.y = clamped
        }
    }

    private func syncScrollAway() {
        if scrollAwayState.isAway != engine.isAwayFromBottom {
            scrollAwayState.isAway = engine.isAwayFromBottom
        }
    }
}
