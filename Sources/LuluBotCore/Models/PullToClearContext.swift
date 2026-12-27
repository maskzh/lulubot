import Foundation

/// 聊天页底部继续上拉清空上下文的判定（与平台无关，iOS 列表只负责上报越界距离）
public enum PullToClearContext {
    /// 拉过这个距离（pt）松手即清空上下文
    public static let threshold: Double = 110

    /// 越过底部继续上拉的距离（未越过为 0）
    /// - offsetY：当前滚动偏移；viewportHeight：可视高度；contentHeight：内容高度；insetTop / insetBottom：生效的上下边距
    public static func overscroll(
        offsetY: Double,
        viewportHeight: Double,
        contentHeight: Double,
        insetTop: Double,
        insetBottom: Double
    ) -> Double {
        // 内容不满一屏时最大偏移就是顶部
        let maxOffsetY = max(contentHeight + insetBottom - viewportHeight, -insetTop)
        return max(0, offsetY - maxOffsetY)
    }

    /// 提示的进度（0...1），到 1 即可松手触发
    public static func progress(overscroll: Double) -> Double {
        min(1, max(0, overscroll / threshold))
    }

    /// 松手时的触发决策
    public enum ReleaseOutcome: Equatable, Sendable {
        /// 未达到触发阈值
        case cancelled
        /// 已达阈值且无回弹减速，可立即触发
        case triggerNow
        /// 已达阈值且列表正在回弹减速，延后至回弹结束后触发，避免回弹中途改内容高度引发抖动
        case deferUntilBounceEnds
    }

    /// 内容增高后自动跟底的执行决策
    public enum FollowBottomDecision: Equatable, Sendable {
        /// 用户正在按住或拖动，跳过本次跟底
        case skip
        /// 列表正在回弹/越界或等待清空上下文触发，延后至回弹落定后再跟底，避免抢写 contentOffset
        case deferUntilBounceEnds
        /// 列表处于静止态，立即跟底
        case performNow
    }

    /// 松手时是否触发
    public static func shouldTrigger(overscroll: Double) -> Bool {
        overscroll >= threshold
    }

    /// 结合松手越界距离与是否进入减速回弹，决定立即触发或回弹结束后触发
    public static func releaseOutcome(overscroll: Double, willDecelerate: Bool) -> ReleaseOutcome {
        guard shouldTrigger(overscroll: overscroll) else { return .cancelled }
        return willDecelerate ? .deferUntilBounceEnds : .triggerNow
    }

    /// 结合当前滚动与回弹状态，决定内容增高后的跟底时机
    public static func followBottomDecision(
        isTracking: Bool,
        isDragging: Bool,
        isDecelerating: Bool,
        bottomOverscroll: Double,
        hasPendingTrigger: Bool
    ) -> FollowBottomDecision {
        if isTracking || isDragging { return .skip }
        if isDecelerating || bottomOverscroll > 0 || hasPendingTrigger { return .deferUntilBounceEnds }
        return .performNow
    }
}
