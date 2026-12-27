import Testing
@testable import LuluBotCore

@Suite("底部上拉清空上下文")
struct PullToClearContextTests {
    @Test("越界距离：内容超过一屏按底部算，不满一屏按顶部算，没越界为 0")
    func overscroll() {
        // 内容 1000、可视 600、底部边距 100：最大偏移 500
        #expect(PullToClearContext.overscroll(offsetY: 590, viewportHeight: 600, contentHeight: 1000, insetTop: 50, insetBottom: 100) == 90)
        #expect(PullToClearContext.overscroll(offsetY: 300, viewportHeight: 600, contentHeight: 1000, insetTop: 50, insetBottom: 100) == 0)
        // 内容 200 不满一屏：最大偏移为 -insetTop
        #expect(PullToClearContext.overscroll(offsetY: -10, viewportHeight: 600, contentHeight: 200, insetTop: 50, insetBottom: 100) == 40)
    }

    @Test("拉过阈值松手才触发，进度封顶 1")
    func trigger() {
        #expect(!PullToClearContext.shouldTrigger(overscroll: PullToClearContext.threshold - 1))
        #expect(PullToClearContext.shouldTrigger(overscroll: PullToClearContext.threshold))
        #expect(PullToClearContext.progress(overscroll: PullToClearContext.threshold / 2) == 0.5)
        #expect(PullToClearContext.progress(overscroll: PullToClearContext.threshold * 3) == 1)
    }

    @Test("松手决策：未达阈值取消，带回弹减速时延后至回弹结束触发，无减速时立即触发")
    func releaseOutcome() {
        #expect(PullToClearContext.releaseOutcome(overscroll: PullToClearContext.threshold - 1, willDecelerate: true) == .cancelled)
        #expect(PullToClearContext.releaseOutcome(overscroll: PullToClearContext.threshold - 1, willDecelerate: false) == .cancelled)
        #expect(PullToClearContext.releaseOutcome(overscroll: PullToClearContext.threshold, willDecelerate: true) == .deferUntilBounceEnds)
        #expect(PullToClearContext.releaseOutcome(overscroll: PullToClearContext.threshold + 20, willDecelerate: false) == .triggerNow)
    }

    @Test("跟底决策：拖动跳过，回弹减速/越界/待触发清空上下文时延后，静止时立即执行")
    func followBottomDecision() {
        #expect(PullToClearContext.followBottomDecision(isTracking: true, isDragging: false, isDecelerating: false, bottomOverscroll: 0, hasPendingTrigger: false) == .skip)
        #expect(PullToClearContext.followBottomDecision(isTracking: false, isDragging: true, isDecelerating: false, bottomOverscroll: 40, hasPendingTrigger: false) == .skip)
        #expect(PullToClearContext.followBottomDecision(isTracking: false, isDragging: false, isDecelerating: true, bottomOverscroll: 40, hasPendingTrigger: false) == .deferUntilBounceEnds)
        #expect(PullToClearContext.followBottomDecision(isTracking: false, isDragging: false, isDecelerating: false, bottomOverscroll: 12, hasPendingTrigger: false) == .deferUntilBounceEnds)
        #expect(PullToClearContext.followBottomDecision(isTracking: false, isDragging: false, isDecelerating: false, bottomOverscroll: 0, hasPendingTrigger: true) == .deferUntilBounceEnds)
        #expect(PullToClearContext.followBottomDecision(isTracking: false, isDragging: false, isDecelerating: false, bottomOverscroll: 0, hasPendingTrigger: false) == .performNow)
    }
}
