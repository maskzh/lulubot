#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@MainActor
@Suite("聊天页交互热区与回到底部按钮布局稳定性")
struct ChatInteractionHitAreaTests {
    /// 测量 SwiftUI 视图在指定容器宽度下的固有拟合尺寸
    private func measureFittingSize<V: View>(_ view: V, width: CGFloat = 480) -> CGSize {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
        host.layoutSubtreeIfNeeded()
        return host.fittingSize
    }

    @Test("回到底部按钮：隐藏态与带未读角标时均保持恒定占位尺寸，防止容器坍缩将退场按钮压到输入框上")
    func jumpToBottomKeepsStableContainerSizeWhenHidden() {
        let visibleSize = measureFittingSize(
            TranscriptJumpToBottomButton(isVisible: true, unreadCount: 0, onTap: {})
        )
        let unreadSize = measureFittingSize(
            TranscriptJumpToBottomButton(isVisible: true, unreadCount: 12, onTap: {})
        )
        let hiddenSize = measureFittingSize(
            TranscriptJumpToBottomButton(isVisible: false, unreadCount: 0, onTap: {})
        )

        #expect(visibleSize.width == DS.Control.jumpToBottomSize)
        #expect(visibleSize.height == TranscriptJumpToBottomButton.containerHeight)
        #expect(unreadSize == visibleSize, "未读徽标外探不应撑大按钮占位槽，visible=\(visibleSize), unread=\(unreadSize)")
        #expect(hiddenSize == visibleSize, "隐藏态占位尺寸不应坍缩，visible=\(visibleSize), hidden=\(hiddenSize)")
    }

    @Test("回复悬停操作栏：有过程步骤时多出「查看过程」图标，没有过程时不占位")
    func replyActionBarAddsProcessButtonOnlyWithSteps() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let process = ReplyProcessInfo(
            steps: [TaskStep(text: "读取文件")],
            startedAt: now,
            finishedAt: now.addingTimeInterval(3)
        )
        let withProcess = measureFittingSize(
            ReplyActionBar(text: "回复内容", date: now, process: process, isIndented: false, onQuote: {})
        )
        let withoutProcess = measureFittingSize(
            ReplyActionBar(text: "回复内容", date: now, isIndented: false, onQuote: {})
        )
        #expect(withProcess.width > withoutProcess.width, "有过程时应多出一个图标按钮的宽度")
    }

    @Test("回复顶部原消息引用按钮：热区高度满足最小舒适点击高度")
    func replyQuoteLabelMeetsMinimumHitHeight() {
        let view = ReplyQuoteLabel(quote: "这是一条原消息摘要", onTap: {})
        let size = measureFittingSize(view)
        #expect(size.height >= DS.Control.disclosureMinHeight, "原消息引用按钮高度过矮会导致点空，实际高度=\(size.height)")
    }

    @Test("用户消息气泡内联微胶囊：视觉与点击高度饱满且不压扁")
    func sentInlinePillMeetsComfortableHeight() {
        let token = InlineToken(kind: .selection, title: "选中的文本片段", symbol: "text.quote", detail: "完整原文内容")
        let view = UserMessageView(
            prompt: "@选中的文本片段",
            segments: [.token(token)],
            date: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let size = measureFittingSize(view)
        // 气泡总高 = 上下内边距 (DS.Bubble.verticalPadding * 2) + 胶囊最小高度
        let expectedMinBubbleHeight = DS.Bubble.verticalPadding * 2 + DS.Control.inlinePillMinHeight
        #expect(size.height >= expectedMinBubbleHeight, "含单个内联胶囊的用户气泡过扁（胶囊高度不足），实际气泡高度=\(size.height)")
    }

    @Test("输入区草稿标签与热区设计令牌满足最小舒适点击尺寸")
    func hitAreaDesignTokensMeetThresholds() {
        #expect(DS.Control.disclosureMinHeight >= 28)
        #expect(DS.Control.inlinePillMinHeight >= 26)
        #expect(DS.Control.inlinePillVisualHeight >= DS.Control.composerInlinePillMinHeight)
        #expect(DS.Control.inlinePillVisualHeight <= DS.Control.inlinePillMinHeight)
        #expect(DS.Control.inlinePillHorizontalPadding == DS.Control.composerInlinePillHorizontalPadding)
        #expect(DS.Control.inlinePillFontSize == DS.FontSize.xs)
        #expect(DS.Control.composerInlinePillMinHeight >= 18)
    }
}
#endif
