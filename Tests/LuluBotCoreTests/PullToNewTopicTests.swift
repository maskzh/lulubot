import Testing
@testable import LuluBotCore

@Suite("底部上拉开启新话题")
struct PullToNewTopicTests {
    @Test("越界距离：内容超过一屏按底部算，不满一屏按顶部算，没越界为 0")
    func overscroll() {
        // 内容 1000、可视 600、底部边距 100：最大偏移 500
        #expect(PullToNewTopic.overscroll(offsetY: 590, viewportHeight: 600, contentHeight: 1000, insetTop: 50, insetBottom: 100) == 90)
        #expect(PullToNewTopic.overscroll(offsetY: 300, viewportHeight: 600, contentHeight: 1000, insetTop: 50, insetBottom: 100) == 0)
        // 内容 200 不满一屏：最大偏移为 -insetTop
        #expect(PullToNewTopic.overscroll(offsetY: -10, viewportHeight: 600, contentHeight: 200, insetTop: 50, insetBottom: 100) == 40)
    }

    @Test("拉过阈值松手才触发，进度封顶 1")
    func trigger() {
        #expect(!PullToNewTopic.shouldTrigger(overscroll: PullToNewTopic.threshold - 1))
        #expect(PullToNewTopic.shouldTrigger(overscroll: PullToNewTopic.threshold))
        #expect(PullToNewTopic.progress(overscroll: PullToNewTopic.threshold / 2) == 0.5)
        #expect(PullToNewTopic.progress(overscroll: PullToNewTopic.threshold * 3) == 1)
    }
}
