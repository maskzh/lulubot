import Foundation
import LuluBotClient
import LuluBotCore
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

    @Test("远距离滚底停在半路最多补滚一次，避免反复补滚抽动")
    func jumpRetryIsBoundedToOnce() {
        let state = TranscriptScrollState()
        state.updateDistanceFromBottom(800)
        #expect(state.beginJumpToBottom())
        // 第一次停在半路触发补滚
        state.updateDistanceFromBottom(500)
        #expect(state.updatePhase(.idle))
        #expect(state.isFollowingBottom)
        // 补滚后若仍未到底则收口，不再无限补滚
        state.updateDistanceFromBottom(400)
        #expect(!state.updatePhase(.idle))
        #expect(!state.isFollowingBottom)
    }

    @Test("已在底部附近发起滚底：不挂载停下补滚标记，避免正常滚底后二次抽动")
    func nearBottomJumpDoesNotArmRedundantCatchUp() {
        let state = TranscriptScrollState()
        state.updateDistanceFromBottom(20)
        #expect(state.beginJumpToBottom())
        #expect(state.isFollowingBottom)
        // 即使停下瞬间几何读数略高于阈值，也不触发多余补滚
        state.updateDistanceFromBottom(100)
        #expect(!state.updatePhase(.idle))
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

    @Test("惯性原地停稳后 .idle 与兜底任务互斥，避免触发两次滚底动画")
    func momentumStopOnlyTriggersOnce() {
        let state = TranscriptScrollState()
        state.updateDistanceFromBottom(800)
        _ = state.updatePhase(.decelerating)
        #expect(!state.beginJumpToBottom())
        // .idle 先触发一次滚底后，兜底任务不应再次执行
        #expect(state.updatePhase(.idle))
        #expect(!state.consumePendingMomentumJump())

        // 若兜底任务先消费，随后滚到底部停下不应再补滚
        state.updateDistanceFromBottom(800)
        _ = state.updatePhase(.decelerating)
        #expect(!state.beginJumpToBottom())
        #expect(state.consumePendingMomentumJump())
        state.updateDistanceFromBottom(0)
        #expect(!state.updatePhase(.idle))
    }

    @Test("惯性停稳前用户重新拖动会取消兜底滚底")
    func dragCancelsMomentumFallback() {
        let state = TranscriptScrollState()
        state.updateDistanceFromBottom(800)
        _ = state.updatePhase(.decelerating)
        #expect(!state.beginJumpToBottom())
        _ = state.updatePhase(.tracking)
        #expect(!state.consumePendingMomentumJump())
    }
}

@MainActor
@Suite("对话流自动滚底合流与收回复锚点切换")
struct TranscriptScrollCoalescingAndAnchorTests {
    @Test("发消息、插话、重试的自动滚底触发条件准确且忽略清空与收回复")
    func autoScrollTriggerRules() {
        // 新发消息同时变化 latestUserKey 与 pendingCount：合流为单次判断
        #expect(TranscriptScrollState.shouldAutoScrollToBottom(
            oldUserKey: "t1-0",
            newUserKey: "t2-0",
            oldPendingCount: 0,
            newPendingCount: 1
        ))
        // 思考中插话（仅 latestUserKey 变化）
        #expect(TranscriptScrollState.shouldAutoScrollToBottom(
            oldUserKey: "t2-0",
            newUserKey: "t2-1",
            oldPendingCount: 1,
            newPendingCount: 1
        ))
        // 点击重试（仅 pendingCount 增加）
        #expect(TranscriptScrollState.shouldAutoScrollToBottom(
            oldUserKey: "t2-0",
            newUserKey: "t2-0",
            oldPendingCount: 0,
            newPendingCount: 1
        ))
        // 收到回复（pendingCount 减少、userKey 不变）：不滚底
        #expect(!TranscriptScrollState.shouldAutoScrollToBottom(
            oldUserKey: "t2-0",
            newUserKey: "t2-0",
            oldPendingCount: 1,
            newPendingCount: 0
        ))
        // 清空会话（newUserKey 变 nil）：不滚底
        #expect(!TranscriptScrollState.shouldAutoScrollToBottom(
            oldUserKey: "t2-0",
            newUserKey: nil,
            oldPendingCount: 0,
            newPendingCount: 0
        ))
    }

    @Test("新回复预编译期间与发布待对齐瞬间暂停钉底锚点，对齐后按位置恢复")
    func suspendsBottomAnchorDuringReplyArrival() {
        let state = TranscriptScrollState()
        // 正常钉底阶段：尺寸变化应钉住底部
        #expect(state.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: nil))

        // 1. 冷缓存回复到达，后台预编译中：提前暂停钉底锚点，防止先往下推
        #expect(!state.shouldAnchorBottomForSizeChanges(awaitingReplyId: "r-1", arrivedReplyId: nil))

        // 2. 预编译完成发布 arrivedReplyId，onChange 对齐首行前同一帧仍暂停钉底
        #expect(!state.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-1"))

        // 3. onChange 接管对齐：解除钉底并允许执行首行对齐
        #expect(state.beginAlignArrivedReply(replyId: "r-1", hasTargetRow: true))
        #expect(state.handledArrivedReplyId == "r-1")
        #expect(!state.isFollowingBottom)
        #expect(!state.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-1"))

        // 4. 短回复滚动停下仍在底部附近：恢复钉底锚点
        state.updateDistanceFromBottom(0)
        #expect(!state.updatePhase(.idle))
        #expect(state.isFollowingBottom)
        #expect(state.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-1"))
    }

    @Test("翻看历史时收到回复不打扰；空回复无目标行时仍记为已处理以恢复锚点")
    func handlesHistoryReadingAndMissingTargetRow() {
        // 翻看历史时收到新回复：记为已处理但不触发对齐
        let readingHistory = TranscriptScrollState()
        _ = readingHistory.updatePhase(.interacting)
        readingHistory.updateDistanceFromBottom(500)
        _ = readingHistory.updatePhase(.idle)
        #expect(!readingHistory.isFollowingBottom)
        #expect(!readingHistory.beginAlignArrivedReply(replyId: "r-2", hasTargetRow: true))
        #expect(readingHistory.handledArrivedReplyId == "r-2")

        // 无目标行的空回复：不解除钉底，且恢复尺寸变化钉底锚点
        let emptyReply = TranscriptScrollState()
        #expect(!emptyReply.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-empty"))
        #expect(!emptyReply.beginAlignArrivedReply(replyId: "r-empty", hasTargetRow: false))
        #expect(emptyReply.isFollowingBottom)
        #expect(emptyReply.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-empty"))
    }

    @Test("重新进入已有 arrivedReplyId 的会话时，初始同步不误暂停钉底锚点")
    func initialArrivedReplySyncPreservesBottomAnchor() {
        let withInit = TranscriptScrollState(initialArrivedReplyId: "r-old")
        #expect(withInit.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-old"))
        // 后续真正的新回复仍会暂停钉底锚点
        #expect(!withInit.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-new"))

        let withAppearSync = TranscriptScrollState()
        withAppearSync.syncInitialArrivedReply("r-old")
        #expect(withAppearSync.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-old"))
        // 二次 onAppear 不会吞掉新到达的回复
        withAppearSync.syncInitialArrivedReply("r-new")
        #expect(!withAppearSync.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-new"))
    }

    @Test("冷缓存新回复在 BotConversationModel 预编译期间暴露 awaitingReplyId，完成后切换为 arrivedReplyId")
    func modelExposesAwaitingReplyIdDuringColdPrepare() async throws {
        let model = BotConversationModel(botId: "bot-scroll-test", fileExists: { _ in false })
        let botId = "bot-scroll-test"
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 首次载入空对话
        model.update(tasks: [])
        #expect(model.awaitingReplyId == nil)
        #expect(model.arrivedReplyId == nil)

        // 用户发送消息进入 pending
        var task = DispatchTask(
            id: "task-cold-\(UUID().uuidString)",
            botId: botId,
            botName: "Bot",
            prompt: "你好",
            inboxDirPath: "/tmp/task-cold",
            createdAt: baseDate
        )
        model.update(tasks: [task])
        #expect(model.pendingCount == 1)
        #expect(model.awaitingReplyId == nil)

        // 收到冷缓存回复（唯一文本确保不命中全局 MarkdownCache）
        let uniqueText = "冷缓存测试回复 \(UUID().uuidString)\n\n第二段正文"
        task.status = .completed
        task.reply = TaskReply(text: uniqueText, createdAt: baseDate.addingTimeInterval(2))
        model.update(tasks: [task])

        let expectedReplyId = "r-\(task.id)"
        #expect(model.pendingCount == 0)
        #expect(model.awaitingReplyId == expectedReplyId)
        #expect(model.arrivedReplyId == nil)

        // 等待后台预编译回填完成
        for _ in 0..<100 where model.arrivedReplyId == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.awaitingReplyId == nil)
        #expect(model.arrivedReplyId == expectedReplyId)
    }

    @Test("短回复被底部夹住未触发 ScrollPhase.idle 时，对齐落定后仍恢复钉底；长回复保持解除钉底")
    func shortReplyRestoresBottomFollowWithoutIdlePhase() {
        // 1. 短回复：零位移或未收到 .idle，落定后距底为 0 必须恢复钉底
        let shortState = TranscriptScrollState()
        shortState.updateDistanceFromBottom(0)
        #expect(shortState.beginAlignArrivedReply(replyId: "r-short", hasTargetRow: true))
        #expect(!shortState.isFollowingBottom)
        shortState.finishAlignArrivedReplyIfNeeded()
        #expect(shortState.isFollowingBottom)
        #expect(shortState.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-short"))

        // 2. 长回复：落定后距底远超阈值，保持不钉底
        let longState = TranscriptScrollState()
        #expect(longState.beginAlignArrivedReply(replyId: "r-long", hasTargetRow: true))
        longState.updateDistanceFromBottom(1600)
        longState.finishAlignArrivedReplyIfNeeded()
        #expect(!longState.isFollowingBottom)
        #expect(!longState.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-long"))

        // 3. 对齐过程中用户手动拖动：取消对齐兜底，不误恢复钉底
        let draggedState = TranscriptScrollState()
        #expect(draggedState.beginAlignArrivedReply(replyId: "r-drag", hasTargetRow: true))
        _ = draggedState.updatePhase(.tracking)
        draggedState.updateDistanceFromBottom(0)
        draggedState.finishAlignArrivedReplyIfNeeded()
        #expect(!draggedState.isFollowingBottom)
    }

    @Test("短回复刚对齐窗口期内弹键盘或连续收到下一条回复仍正常贴底/对齐，长回复不打扰")
    func viewportShrinkAndConsecutiveRepliesDuringAlignWindow() {
        // 短回复对齐窗口期内弹出键盘：立即恢复钉底并返回 true
        let keyboardShort = TranscriptScrollState()
        keyboardShort.updateDistanceFromBottom(0)
        #expect(keyboardShort.beginAlignArrivedReply(replyId: "r-1", hasTargetRow: true))
        #expect(keyboardShort.consumeViewportShrinkFollow())
        #expect(keyboardShort.isFollowingBottom)

        // 长回复对齐窗口期内弹出键盘：不拉到底部
        let keyboardLong = TranscriptScrollState()
        #expect(keyboardLong.beginAlignArrivedReply(replyId: "r-long", hasTargetRow: true))
        keyboardLong.updateDistanceFromBottom(1400)
        #expect(!keyboardLong.consumeViewportShrinkFollow())
        #expect(!keyboardLong.isFollowingBottom)

        // 群聊多 Bot 连续短回复：第一条短回复尚未落定时，第二条仍可正常对齐
        let groupShort = TranscriptScrollState()
        groupShort.updateDistanceFromBottom(0)
        #expect(groupShort.beginAlignArrivedReply(replyId: "r-g1", hasTargetRow: true))
        #expect(groupShort.beginAlignArrivedReply(replyId: "r-g2", hasTargetRow: true))
        #expect(groupShort.handledArrivedReplyId == "r-g2")

        // 第一条为长回复时，紧随其后的第二条不抢占阅读位置
        let groupLong = TranscriptScrollState()
        #expect(groupLong.beginAlignArrivedReply(replyId: "r-gl1", hasTargetRow: true))
        groupLong.updateDistanceFromBottom(1500)
        #expect(!groupLong.beginAlignArrivedReply(replyId: "r-gl2", hasTargetRow: true))
        #expect(groupLong.handledArrivedReplyId == "r-gl2")
    }

    @Test("复用滚动容器切换会话时重置 handledArrivedReplyId，不锁死新会话锚点")
    func resetForConversationSyncsHandledReply() {
        let state = TranscriptScrollState(initialArrivedReplyId: "r-bot-a")
        _ = state.updatePhase(.interacting)
        state.updateDistanceFromBottom(500)
        #expect(!state.isFollowingBottom)

        state.resetForConversation(arrivedReplyId: "r-bot-b")
        #expect(state.isFollowingBottom)
        #expect(!state.isAwayFromBottom)
        #expect(state.handledArrivedReplyId == "r-bot-b")
        #expect(state.shouldAnchorBottomForSizeChanges(awaitingReplyId: nil, arrivedReplyId: "r-bot-b"))
    }

    @Test("冷启动快照先发 .bots 后发 .tasks 时，不把历史最后一条回复误判为新到达回复")
    func coldSnapshotBotsBeforeTasksDoesNotTriggerArrival() async throws {
        let mirror = EngineMirror()
        let models = ConversationModels(mirror: mirror, chatFontSize: .mobile, showsReplyActions: false)
        let bot = Bot(id: "cold-snap-bot", name: "ColdBot", agentId: "codex", workspacePath: "/tmp/cold")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 模拟 EngineSnapshot.events 顺序：先 .bots，再 .tasks（此时 hasLoadedSnapshot 仍为 false）
        mirror.apply(.bots([bot]))
        models.apply(.bots([bot]))

        var historical = DispatchTask(
            id: "hist-\(UUID().uuidString)",
            botId: bot.id,
            botName: bot.name,
            prompt: "历史问题",
            inboxDirPath: "/tmp/hist",
            createdAt: baseDate,
            completedAt: baseDate.addingTimeInterval(3),
            status: .completed,
            reply: TaskReply(text: "历史冷缓存回复 \(UUID().uuidString)\n\n第二段", createdAt: baseDate.addingTimeInterval(3))
        )
        mirror.apply(.tasks([historical]))
        models.apply(.tasks([historical]))

        let model = models.model(for: bot.id)
        #expect(model.awaitingReplyId == nil)
        #expect(model.arrivedReplyId == nil)

        // 等待后台预编译完成：历史回复仍不应发布为新到达回复
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.awaitingReplyId == nil)
        #expect(model.arrivedReplyId == nil)

        // 后续真正的新回复仍可正常触发 awaitingReplyId -> arrivedReplyId
        let fresh = DispatchTask(
            id: "fresh-\(UUID().uuidString)",
            botId: bot.id,
            botName: bot.name,
            prompt: "新问题",
            inboxDirPath: "/tmp/fresh",
            createdAt: baseDate.addingTimeInterval(60),
            completedAt: baseDate.addingTimeInterval(62),
            status: .completed,
            reply: TaskReply(text: "真正的新回复 \(UUID().uuidString)", createdAt: baseDate.addingTimeInterval(62))
        )
        historical.status = .completed
        mirror.apply(.tasks([fresh, historical]))
        models.apply(.tasks([fresh, historical]))
        for _ in 0..<100 where model.arrivedReplyId == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.awaitingReplyId == nil)
        #expect(model.arrivedReplyId == "r-\(fresh.id)")
    }
}
