#if os(macOS)
import Foundation
import Testing
@testable import LuluBot

@Suite("Mac 对话重挂滚底基线")
struct TranscriptAttachBaselineTests {
    @Test("重挂按首次加载同步基线时不重放离线新消息的滚底触发")
    func attachSyncDoesNotReplayOfflineScrollTriggers() {
        var baseline = TranscriptSyncBaseline(userKey: "u1-0", pendingCount: 0, arrivedReplyId: nil)
        // 脱离期间另一端追加了新消息与回复
        let attachTriggers = baseline.consume(
            latestUserKey: "u2-0",
            pendingCount: 1,
            arrivedReplyId: "r1",
            isInitialLoad: true
        )
        #expect(attachTriggers == TranscriptSyncBaseline.Triggers())
        #expect(baseline.userKey == "u2-0")
        #expect(baseline.pendingCount == 1)
        #expect(baseline.arrivedReplyId == "r1")

        // 重挂后的正常刷新不再重复触发离线事件
        let nextTriggers = baseline.consume(
            latestUserKey: "u2-0",
            pendingCount: 1,
            arrivedReplyId: "r1",
            isInitialLoad: false
        )
        #expect(!nextTriggers.userMessageAdded)
        #expect(!nextTriggers.pendingIncreased)
        #expect(!nextTriggers.replyArrived)

        // 之后真正的新发送仍正常触发滚底
        let freshTriggers = baseline.consume(
            latestUserKey: "u3-0",
            pendingCount: 1,
            arrivedReplyId: "r1",
            isInitialLoad: false
        )
        #expect(freshTriggers.userMessageAdded)
    }
}
#endif
