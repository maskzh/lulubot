import CoreGraphics
import Testing
@testable import LuluBotCore

@Suite("收到回复时的智能滚动")
struct ReplyScrollPolicyTests {
    @Test("回复低于或等于视口高度时滚到底部")
    func shortReplyScrollsToBottom() {
        #expect(ReplyScrollPolicy.target(rowHeights: [40, 120, 30], viewportHeight: 600) == .bottom)
        #expect(ReplyScrollPolicy.target(rowHeights: [300, 300], viewportHeight: 600) == .bottom)
    }

    @Test("回复高于视口高度时顶部对齐视口顶部")
    func tallReplyAlignsTop() {
        #expect(ReplyScrollPolicy.target(rowHeights: [300, 300.5], viewportHeight: 600) == .replyTop)
        #expect(ReplyScrollPolicy.target(rowHeights: [900], viewportHeight: 600) == .replyTop)
    }

    @Test("有行未实例化时按长回复处理")
    func unmeasuredRowsAlignTop() {
        #expect(ReplyScrollPolicy.target(rowHeights: [40, nil], viewportHeight: 600) == .replyTop)
        #expect(ReplyScrollPolicy.target(rowHeights: [nil, nil], viewportHeight: 600) == .replyTop)
        #expect(ReplyScrollPolicy.target(rowHeights: [700, nil], viewportHeight: 600) == .replyTop)
    }

    @Test("视口高度异常时不滚动")
    func invalidViewportSkips() {
        #expect(ReplyScrollPolicy.target(rowHeights: [40], viewportHeight: 0) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [40], viewportHeight: -10) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [40], viewportHeight: .nan) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [40], viewportHeight: .infinity) == nil)
    }

    @Test("内容高度异常或尚未测量时不滚动")
    func invalidContentSkips() {
        #expect(ReplyScrollPolicy.target(rowHeights: [], viewportHeight: 600) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [0, 0], viewportHeight: 600) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [40, -1], viewportHeight: 600) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [40, .nan], viewportHeight: 600) == nil)
        #expect(ReplyScrollPolicy.target(rowHeights: [.infinity], viewportHeight: 600) == nil)
    }
}
