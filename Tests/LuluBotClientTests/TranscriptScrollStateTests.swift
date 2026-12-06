import SwiftUI
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("对话流回到底部")
struct TranscriptScrollStateTests {
    @Test("滚动惯性中点了回到底部：惯性停下时还没到底就再滚一次，不因停在半路取消钉底")
    func jumpSurvivesMomentum() {
        let state = TranscriptScrollState()
        state.updateDistanceFromBottom(800)
        _ = state.beginJumpToBottom()
        // 惯性把位置带走，停下时仍离底部很远
        state.updateDistanceFromBottom(600)
        #expect(state.updatePhase(.idle))
        #expect(state.isFollowingBottom)
        // 第二次滚到底后停下
        state.updateDistanceFromBottom(0)
        #expect(!state.updatePhase(.idle))
        #expect(state.isFollowingBottom)
    }

    @Test("点了回到底部后用户又拖动：放弃这次跳转，停下时按位置判定")
    func dragCancelsPendingJump() {
        let state = TranscriptScrollState()
        _ = state.beginJumpToBottom()
        _ = state.updatePhase(.interacting)
        state.updateDistanceFromBottom(600)
        #expect(!state.updatePhase(.idle))
        #expect(!state.isFollowingBottom)
    }
}

@MainActor
@Suite("对话流回到底部：惯性中立即生效")
struct TranscriptJumpDuringMomentumTests {
    @Test("惯性滚动中点击要先原地停住再带动画滚动，静止时直接带动画滚动")
    func jumpsWithoutAnimationWhileDecelerating() {
        let state = TranscriptScrollState()
        _ = state.updatePhase(.decelerating)
        #expect(!state.beginJumpToBottom())
        _ = state.updatePhase(.idle)
        #expect(state.beginJumpToBottom())
    }
}
