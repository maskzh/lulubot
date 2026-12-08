import Foundation
import LuluBotCore
import Testing

@Suite("iOS 整条回复右滑引用策略")
struct ReplySwipeQuotePolicyTests {
    @Test("手势启动判定：避开左边缘返回区，且仅向右水平主导时触发")
    func shouldBeginChecksEdgeAndDirection() {
        // 落在左边缘系统返回区，不启动
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: 16, velocityX: 200, velocityY: 0))
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: ReplySwipeQuotePolicy.edgeBackExclusionWidth, velocityX: 200, velocityY: 0))
        // 向左滑动或速度过低，不启动
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: 80, velocityX: -120, velocityY: 0))
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: 80, velocityX: 10, velocityY: 0))
        // 纵向或斜向滚动主导，不启动
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: 80, velocityX: 100, velocityY: 120))
        #expect(!ReplySwipeQuotePolicy.shouldBegin(startX: 80, velocityX: 100, velocityY: -90))
        // 正常水平右滑主导，允许启动
        #expect(ReplySwipeQuotePolicy.shouldBegin(startX: 80, velocityX: 180, velocityY: 40))
        #expect(ReplySwipeQuotePolicy.shouldBegin(startX: 40, velocityX: 100, velocityY: -30))
    }

    @Test("嵌套横向滚动容器仅在可滚动且未回最左端时避让")
    func innerHorizontalScrollDeferral() {
        // 内容未超宽，不可横向滚动 -> 不避让
        #expect(!ReplySwipeQuotePolicy.shouldDeferToInnerHorizontalScroll(
            contentWidth: 300, boundsWidth: 320, contentOffsetX: 0, adjustedLeftInset: 0
        ))
        // 内容超宽但已贴近最左端 -> 允许右滑接管为引用
        #expect(!ReplySwipeQuotePolicy.shouldDeferToInnerHorizontalScroll(
            contentWidth: 640, boundsWidth: 320, contentOffsetX: 0, adjustedLeftInset: 0
        ))
        #expect(!ReplySwipeQuotePolicy.shouldDeferToInnerHorizontalScroll(
            contentWidth: 640, boundsWidth: 320, contentOffsetX: -16, adjustedLeftInset: 16
        ))
        // 内容超宽且向右滚动过 -> 优先让内部滚回左侧
        #expect(ReplySwipeQuotePolicy.shouldDeferToInnerHorizontalScroll(
            contentWidth: 640, boundsWidth: 320, contentOffsetX: 24, adjustedLeftInset: 0
        ))
    }

    @Test("阻尼位移计算：负位移归零、阈值内 1:1 跟手、超阈值单调渐近上限")
    func dampedTranslationCurveAndThreshold() {
        #expect(ReplySwipeQuotePolicy.dampedTranslation(for: -20) == 0)
        #expect(ReplySwipeQuotePolicy.dampedTranslation(for: 0) == 0)
        #expect(ReplySwipeQuotePolicy.dampedTranslation(for: 24) == 24)

        let atThreshold = ReplySwipeQuotePolicy.dampedTranslation(for: ReplySwipeQuotePolicy.triggerThreshold)
        #expect(atThreshold == ReplySwipeQuotePolicy.triggerThreshold)
        #expect(ReplySwipeQuotePolicy.isTriggered(dampedX: atThreshold))
        #expect(!ReplySwipeQuotePolicy.isTriggered(dampedX: atThreshold - 0.5))

        let beyond = ReplySwipeQuotePolicy.dampedTranslation(for: 120)
        let farBeyond = ReplySwipeQuotePolicy.dampedTranslation(for: 500)
        #expect(beyond > atThreshold)
        #expect(farBeyond > beyond)
        #expect(farBeyond < ReplySwipeQuotePolicy.maxTranslation)
    }

    @Test("拉动进度归一化范围在 0...1")
    func progressClamping() {
        #expect(ReplySwipeQuotePolicy.progress(for: -10) == 0)
        #expect(ReplySwipeQuotePolicy.progress(for: 0) == 0)
        #expect(ReplySwipeQuotePolicy.progress(for: ReplySwipeQuotePolicy.triggerThreshold / 2) == 0.5)
        #expect(ReplySwipeQuotePolicy.progress(for: ReplySwipeQuotePolicy.triggerThreshold) == 1)
        #expect(ReplySwipeQuotePolicy.progress(for: ReplySwipeQuotePolicy.maxTranslation) == 1)
    }

    @Test("按引用分组 ID 归组：单聊多段回复整组命中，用户主消息与追发各自独立命中")
    func matchingIndicesGroupsAllRowsOfSameQuoteTarget() {
        let rows: [String?] = [
            nil,          // 时间分隔
            "u-t1",       // 用户主消息
            "f-fu1",      // 用户追发消息
            "r-t1",       // 标题块
            "r-t1",       // 段落块
            "r-t1",       // 代码块
            "r-t1",       // 附件块
            nil,          // 内联交互卡片
            "r-t2",       // 下一条回复
            "r-t2"
        ]
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "u-t1") == [1])
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "f-fu1") == [2])
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "r-t1") == [3, 4, 5, 6])
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "r-t2") == [8, 9])
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "missing").isEmpty)
        #expect(ReplySwipeQuotePolicy.matchingIndices(in: rows, targetQuoteId: "").isEmpty)
    }

    @Test("引用徽章垂直居中裁剪到可视区域，超长回复依然落在屏幕内")
    func indicatorCenterYClampsToVisibleViewport() {
        // 完全在视口内的回复：取回复自身中点
        #expect(ReplySwipeQuotePolicy.indicatorCenterY(
            groupMinY: 200, groupMaxY: 400, visibleMinY: 100, visibleMaxY: 800
        ) == 300)

        // 顶部滚出视口的长回复：按可见区间 [100, 400] 居中
        #expect(ReplySwipeQuotePolicy.indicatorCenterY(
            groupMinY: -300, groupMaxY: 400, visibleMinY: 100, visibleMaxY: 800
        ) == 250)

        // 上下都超出视口的超长回复：落在当前视口垂直中心
        #expect(ReplySwipeQuotePolicy.indicatorCenterY(
            groupMinY: -200, groupMaxY: 1400, visibleMinY: 100, visibleMaxY: 700
        ) == 400)
    }
}
