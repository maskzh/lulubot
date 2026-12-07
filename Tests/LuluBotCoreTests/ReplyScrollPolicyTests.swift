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

@Suite("对话流统一滚动状态机")
struct TranscriptScrollEngineTests {
    @Test("未滚动前使用容器高度兜底视口高度，优先使用滚动几何净高")
    func viewportHeightFallbackOrder() {
        var engine = TranscriptScrollEngine()
        #expect(engine.effectiveViewportHeight == 0)

        engine.updateContainerHeight(540)
        #expect(engine.effectiveViewportHeight == 540)

        engine.markAppeared()
        // 滚动几何首帧 scrollViewportHeight 为 0 时回退 visibleHeight
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 800,
            visibleMinY: 200,
            visibleMaxY: 700,
            visibleHeight: 500,
            scrollViewportHeight: 0
        ))
        #expect(engine.effectiveViewportHeight == 500)

        // 精准扣除内边距后的 scrollViewportHeight > 0 时优先采用
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 800,
            visibleMinY: 200,
            visibleMaxY: 700,
            visibleHeight: 500,
            scrollViewportHeight: 460
        ))
        #expect(engine.effectiveViewportHeight == 460)
    }

    @Test("冷缓存占位或新内容撑高底部时不会误判为用户翻看历史")
    func contentGrowthDoesNotMarkReadingHistory() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        // 初始贴底
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1000,
            visibleMinY: 400,
            visibleMaxY: 1000,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(!engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)

        // 冷缓存占位把内容撑高 400pt，用户未向上滚动（visibleMinY 不变）
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1400,
            visibleMinY: 400,
            visibleMaxY: 1000,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)

        // 随后再次触发无关布局回调（内容高度未再变化），依然不应误判翻看历史
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1400,
            visibleMinY: 400,
            visibleMaxY: 1000,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(!engine.isUserReadingHistory)

        // 新回复预编译完成到达，应正常进入回复跟踪并滚到回复顶部
        let began = engine.beginArrivedReply("r-1")
        #expect(began)
        let action = engine.resolveReplyScroll(replyId: "r-1", rowHeights: [320, 400])
        #expect(action == .toReplyTop(replyId: "r-1", animated: true))
    }

    @Test("用户主动向上滚动翻看历史时不打扰，发消息后重置并跟随 loading 补滚")
    func userReadingHistoryAndSendFollowBottom() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1500,
            visibleMinY: 900,
            visibleMaxY: 1500,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        // 用户向上滚动 300pt
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1500,
            visibleMinY: 600,
            visibleMaxY: 1200,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(engine.isAwayFromBottom)
        #expect(engine.isUserReadingHistory)
        // 翻看历史期间收到回复不滚动
        let ignoredWhileReading = engine.beginArrivedReply("r-1")
        #expect(!ignoredWhileReading)

        // 用户发送新消息：立刻重置翻看历史并滚底
        let sendAction = engine.beginFollowingBottom()
        #expect(sendAction == .toBottom(animated: true))
        #expect(!engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)

        // 思考态 loading 晚一帧完成布局撑高内容 -> 触发补滚到底
        let followAction = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1620,
            visibleMinY: 900,
            visibleMaxY: 1500,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(followAction == .toBottom(animated: true))
        #expect(!engine.isAwayFromBottom)

        // 发送跟随期间若用户主动大幅上滚，立即打断跟随
        let interruptAction = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1620,
            visibleMinY: 700,
            visibleMaxY: 1300,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(interruptAction == .none)
        #expect(engine.mode == .idle)
        #expect(engine.isUserReadingHistory)
    }

    @Test("短回复首帧行高未测完先滚顶部，行高落定后自动纠正为滚底；长回复窗口结束后尊重阅读位置")
    func replyLayoutRefinementAndFollowWindowEnd() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        // 短回复到达：首帧第 2 行尚未测量
        let beganShort = engine.beginArrivedReply("r-short")
        #expect(beganShort)
        #expect(engine.resolveReplyScroll(replyId: "r-short", rowHeights: [40, nil]) == .toReplyTop(replyId: "r-short", animated: true))
        // 第 2 行布局落定，总高 140 <= 600，自动纠正为滚底
        #expect(engine.resolveReplyScroll(replyId: "r-short", rowHeights: [40, 100]) == .toBottom(animated: true))
        // 重复相同目标不再多余触发滚动
        #expect(engine.resolveReplyScroll(replyId: "r-short", rowHeights: [40, 100]) == .none)
        engine.endFollowWindow()
        #expect(!engine.isUserReadingHistory)

        // 长回复到达并滚到顶部，底部仍在视口下方（距底 300pt > 120pt）
        let beganLong = engine.beginArrivedReply("r-long")
        #expect(beganLong)
        #expect(engine.resolveReplyScroll(replyId: "r-long", rowHeights: [400, 500]) == .toReplyTop(replyId: "r-long", animated: true))
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1800,
            visibleMinY: 900,
            visibleMaxY: 1500,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(engine.isAwayFromBottom)

        // 跟随窗口到期后，因停留在长回复顶部，不打扰后续新回复直到用户滑到底部
        engine.endFollowWindow()
        #expect(engine.isUserReadingHistory)
        let ignoredAtLongTop = engine.beginArrivedReply("r-next")
        #expect(!ignoredAtLongTop)

        // 用户滑回底部后恢复自动滚动
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1800,
            visibleMinY: 1200,
            visibleMaxY: 1800,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(!engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)
        let resumedNext = engine.beginArrivedReply("r-next")
        #expect(resumedNext)
    }

    @Test("复现场景：progress 与多次 followUp 后移除思考态并插入长回复导致 visibleMinY 上移，不误判翻看历史且能补滚到回复顶部")
    func progressAndFollowUpsThenLongReplyDoesNotMissScroll() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(400)
        engine.markAppeared()

        // 1. 发消息 + 收到 progress + 发 2 条 followUp 后贴底（mode 回到 idle）
        _ = engine.beginFollowingBottom()
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 789,
            visibleMinY: 389,
            visibleMaxY: 789,
            visibleHeight: 400,
            scrollViewportHeight: 400
        ))
        engine.endFollowWindow()
        #expect(engine.mode == .idle)
        #expect(!engine.isUserReadingHistory)

        // 2. 最终长回复冷缓存到达：同帧移除 __thinking__ 使 visibleMinY 掉 65pt，同时 fallback 文本撑高 contentHeight 764pt
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1553,
            visibleMinY: 324,
            visibleMaxY: 724,
            visibleHeight: 400,
            scrollViewportHeight: 400
        ))
        #expect(engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)

        // 3. 后台预编译完成发布 arrivedReplyId：必须正常进入回复跟踪并首帧滚向 replyTop
        let began = engine.beginArrivedReply("r-t1")
        #expect(began)
        #expect(engine.resolveReplyScroll(replyId: "r-t1", rowHeights: [24, nil, nil, nil]) == .toReplyTop(replyId: "r-t1", animated: true))

        // 4. NSTableView 懒加载后续回复块使 contentHeight 继续增长，必须触发 replyTop 补滚
        let growAction = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1920,
            visibleMinY: 479,
            visibleMaxY: 879,
            visibleHeight: 400,
            scrollViewportHeight: 400
        ))
        #expect(growAction == .toReplyTop(replyId: "r-t1", animated: true))

        // 5. 行高回调携带 realignIfSameTarget 也能触发同目标重对齐
        let realignAction = engine.resolveReplyScroll(
            replyId: "r-t1",
            rowHeights: [24, 240, 260, 240],
            realignIfSameTarget: true
        )
        #expect(realignAction == .toReplyTop(replyId: "r-t1", animated: true))
    }

    @Test("真实手势上滚即使伴随懒加载内容高度变化也应判定翻看历史")
    func liveScrollUpWithContentHeightChangeMarksReadingHistory() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1500,
            visibleMinY: 900,
            visibleMaxY: 1500,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))

        engine.beginUserLiveScroll()
        #expect(engine.isUserLiveScrolling)
        // 用户手势上滚同时触发上方历史行懒加载，contentHeight 同步变化
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1620,
            visibleMinY: 600,
            visibleMaxY: 1200,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        engine.endUserLiveScroll()
        #expect(!engine.isUserLiveScrolling)
        #expect(engine.isAwayFromBottom)
        #expect(engine.isUserReadingHistory)
        let ignored = engine.beginArrivedReply("r-ignored")
        #expect(!ignored)
    }

    @Test("短回复跟随底部窗口到期时即使动画未落底也不误判翻看历史")
    func bottomTargetFollowWindowEndDoesNotMarkReadingHistory() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        let began = engine.beginArrivedReply("r-short")
        #expect(began)
        #expect(engine.resolveReplyScroll(replyId: "r-short", rowHeights: [80, 120]) == .toBottom(animated: true))
        // 动画尚未到达底部，距离底部仍 > 120
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 1400,
            visibleMinY: 600,
            visibleMaxY: 1200,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(engine.isAwayFromBottom)

        engine.endFollowWindow()
        #expect(engine.mode == .idle)
        #expect(!engine.isUserReadingHistory)
    }
}

@Suite("新回复到达发布时机")
struct ReplyArrivalTrackerTests {
    @Test("首次加载历史不触发，空对话初始化后直接收到回复可正常触发")
    func initialLoadVsEmptyConversation() {
        // 已有历史的对话：首次加载不触发
        var withHistory = ReplyArrivalTracker()
        let firstDetects = withHistory.consumeDetectsArrival()
        #expect(!firstDetects)
        withHistory.recordTimeline(latestReplyId: "r-old", detectsArrival: firstDetects)
        #expect(withHistory.publishIfReady(pendingItemIds: []) == nil)

        // 空对话：首次加载空列表标记已初始化，随后直接收到回复可触发
        var emptyBot = ReplyArrivalTracker()
        let emptyFirstDetects = emptyBot.consumeDetectsArrival()
        #expect(!emptyFirstDetects)
        let secondDetects = emptyBot.consumeDetectsArrival()
        #expect(secondDetects)
        emptyBot.recordTimeline(latestReplyId: "r-first", detectsArrival: secondDetects)
        #expect(emptyBot.publishIfReady(pendingItemIds: []) == "r-first")
    }

    @Test("后台预编译未完成时不提前发布，期间重复更新不丢失，完成后正常发布")
    func waitsForBackgroundPrepareAcrossUpdates() {
        var tracker = ReplyArrivalTracker()
        _ = tracker.consumeDetectsArrival()
        tracker.recordTimeline(latestReplyId: "r-0", detectsArrival: false)

        // 新回复 r-1 到达，仍在后台预编译中
        tracker.recordTimeline(latestReplyId: "r-1", detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.publishIfReady(pendingItemIds: ["r-1"]) == nil)
        #expect(tracker.awaitingReplyId == "r-1")

        // 预编译期间再次发生 tasks 刷新，latestReplyId 仍为 r-1，awaitingReplyId 不应丢失
        tracker.recordTimeline(latestReplyId: "r-1", detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.publishIfReady(pendingItemIds: ["r-1"]) == nil)
        #expect(tracker.awaitingReplyId == "r-1")

        // 后台预编译完成，正式发布 r-1
        #expect(tracker.publishIfReady(pendingItemIds: []) == "r-1")
        #expect(tracker.arrivedReplyId == "r-1")
        #expect(tracker.awaitingReplyId == nil)
    }

    @Test("progress 过程说明与正式 reply 依次到达时分别触发发布")
    func progressThenFinalReply() {
        var tracker = ReplyArrivalTracker()
        _ = tracker.consumeDetectsArrival()
        tracker.recordTimeline(latestReplyId: nil, detectsArrival: false)

        // 先收到 progress 0
        tracker.recordTimeline(latestReplyId: "p-t1-0", detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.publishIfReady(pendingItemIds: []) == "p-t1-0")

        // 再收到正式 reply
        tracker.recordTimeline(latestReplyId: "r-t1", detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.publishIfReady(pendingItemIds: []) == "r-t1")
    }

    @Test("预编译期间会话被清空时清理 awaitingReplyId，避免发布已删除的回复 ID")
    func clearsAwaitingReplyWhenTimelineBecomesEmpty() {
        var tracker = ReplyArrivalTracker()
        _ = tracker.consumeDetectsArrival()
        tracker.recordTimeline(latestReplyId: "r-0", detectsArrival: false)

        tracker.recordTimeline(latestReplyId: "r-1", detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.publishIfReady(pendingItemIds: ["r-1"]) == nil)
        #expect(tracker.awaitingReplyId == "r-1")

        // 会话清空后无任何回复
        tracker.recordTimeline(latestReplyId: nil, detectsArrival: tracker.consumeDetectsArrival())
        #expect(tracker.awaitingReplyId == nil)
        #expect(tracker.publishIfReady(pendingItemIds: []) == nil)
        #expect(tracker.arrivedReplyId == nil)
    }
}

@Suite("原生平滑滚动坐标与防抖计算")
struct TranscriptScrollGeometryTests {
    @Test("翻转坐标系下滚到底部正确计入 bottom inset 并在内容不足一屏时夹紧到顶部")
    func bottomOriginFlipped() {
        let normal = ScrollViewportMetrics(
            documentHeight: 2000,
            clipHeight: 600,
            insetTop: 64,
            insetBottom: 80,
            isFlipped: true
        )
        // maxY = 2000 - 600 + 80 = 1480
        #expect(TranscriptScrollGeometry.bottomOriginY(for: normal) == 1480)
        #expect(TranscriptScrollGeometry.originRange(for: normal) == (-64)...1480)

        // 短内容（高度 300 < 净可视高度 456）应夹紧在 minY = -insetTop
        let short = ScrollViewportMetrics(
            documentHeight: 300,
            clipHeight: 600,
            insetTop: 64,
            insetBottom: 80,
            isFlipped: true
        )
        #expect(TranscriptScrollGeometry.bottomOriginY(for: short) == -64)
        #expect(TranscriptScrollGeometry.originRange(for: short) == (-64)...(-64))
    }

    @Test("翻转坐标系下滚到回复首行顶部正确避开 top inset 并夹紧边界")
    func rowTopOriginFlipped() {
        let metrics = ScrollViewportMetrics(
            documentHeight: 2000,
            clipHeight: 600,
            insetTop: 64,
            insetBottom: 80,
            isFlipped: true
        )
        // 中间行：rowMinY 900 -> 900 - 64 = 836
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 900, rowMaxY: 1100, metrics: metrics) == 836)
        // 最顶行：rowMinY 0 -> -64（贴顶部安全区下沿）
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 0, rowMaxY: 80, metrics: metrics) == -64)
        // 靠底短回复：rowMinY 1800 -> raw 1736 超过 maxY 1480，夹紧到 1480
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 1800, rowMaxY: 1950, metrics: metrics) == 1480)
    }

    @Test("非翻转坐标系下滚到底部与行顶部对称正确")
    func nonFlippedGeometry() {
        let metrics = ScrollViewportMetrics(
            documentHeight: 2000,
            clipHeight: 600,
            insetTop: 64,
            insetBottom: 80,
            isFlipped: false
        )
        // 非翻转：底部为 minY = -insetBottom = -80，顶部为 maxY = 2000 - 600 + 64 = 1464
        #expect(TranscriptScrollGeometry.originRange(for: metrics) == (-80)...1464)
        #expect(TranscriptScrollGeometry.bottomOriginY(for: metrics) == -80)
        // 行顶 rowMaxY = 1200 -> 1200 - (600 - 64) = 664
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 1000, rowMaxY: 1200, metrics: metrics) == 664)
    }

    @Test("异常几何输入安全返回 nil")
    func invalidMetricsReturnNil() {
        let zeroClip = ScrollViewportMetrics(documentHeight: 1000, clipHeight: 0)
        #expect(TranscriptScrollGeometry.originRange(for: zeroClip) == nil)
        #expect(TranscriptScrollGeometry.bottomOriginY(for: zeroClip) == nil)

        let nanDoc = ScrollViewportMetrics(documentHeight: .nan, clipHeight: 600)
        #expect(TranscriptScrollGeometry.originRange(for: nanDoc) == nil)

        let valid = ScrollViewportMetrics(documentHeight: 1000, clipHeight: 600)
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: .infinity, rowMaxY: 100, metrics: valid) == nil)
        #expect(TranscriptScrollGeometry.clampOriginY(.nan, for: valid) == nil)
    }

    @Test("平滑滚动目标去重避免跟随窗口重复重置抖动")
    func skipAnimationDeduplication() {
        // 静止且已在目标位置（容差内）-> 跳过
        #expect(TranscriptScrollGeometry.shouldSkipAnimation(currentY: 500, targetY: 500.6, activeTargetY: nil))
        // 静止但距目标较远 -> 执行动画
        #expect(!TranscriptScrollGeometry.shouldSkipAnimation(currentY: 500, targetY: 620, activeTargetY: nil))
        // 正在向 800 滚动，跟随窗口再次算出 800.4 -> 跳过不重置
        #expect(TranscriptScrollGeometry.shouldSkipAnimation(currentY: 520, targetY: 800.4, activeTargetY: 800))
        // 正在向 800 滚动，但新内容撑高导致目标变为 920 -> 不跳过，平滑重定向
        #expect(!TranscriptScrollGeometry.shouldSkipAnimation(currentY: 520, targetY: 920, activeTargetY: 800))
    }

    @Test("用户主动滚动打断程序自动跟随模式")
    func userScrollInterruptsFollowingModes() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        _ = engine.beginFollowingBottom()
        #expect(engine.mode == .followingBottom)
        engine.interruptByUserScroll()
        #expect(engine.mode == .idle)

        let began = engine.beginArrivedReply("r-1")
        #expect(began)
        engine.interruptByUserScroll()
        #expect(engine.mode == .idle)
    }

    @Test("显式跳转取消底部跟随，跳到历史消息后不再误拉回底部且保留回到底部按钮")
    func jumpToRowCancelsFollowingAndPreservesHistoryReading() {
        var engine = TranscriptScrollEngine()
        engine.updateContainerHeight(600)
        engine.markAppeared()

        // 正在跟随底部
        #expect(engine.beginFollowingBottom() == .toBottom(animated: true))
        #expect(engine.mode == .followingBottom)
        _ = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 2000,
            visibleMinY: 1400,
            visibleMaxY: 2000,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))

        // 点击引用跳转到历史行（同时模拟展开历史导致 contentHeight 增大）
        let jumpAction = engine.beginJumpToRow("u-old")
        #expect(jumpAction == .toRowCenter(rowId: "u-old", animated: true))
        #expect(engine.mode == .idle)
        #expect(engine.isUserReadingHistory)

        // 滚动几何更新到上方历史位置（即使内容高度同时增长，也绝不拉回底部）
        let afterJump = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 3600,
            visibleMinY: 200,
            visibleMaxY: 800,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(afterJump == .none)
        #expect(engine.isAwayFromBottom)
        #expect(engine.isUserReadingHistory)

        // 跳转后停留历史期间有新回复到达，不应打扰用户
        let beganNew = engine.beginArrivedReply("r-new")
        #expect(!beganNew)

        // 若目标行就在底部附近（未远离底部），自动恢复贴底状态
        _ = engine.beginJumpToRow("u-recent")
        let nearBottom = engine.handleScrollGeometry(ScrollGeometrySnapshot(
            contentHeight: 3600,
            visibleMinY: 2950,
            visibleMaxY: 3550,
            visibleHeight: 600,
            scrollViewportHeight: 600
        ))
        #expect(nearBottom == .none)
        #expect(!engine.isAwayFromBottom)
        #expect(!engine.isUserReadingHistory)
    }

    @Test("行顶部对齐支持附加顶部呼吸留白并正确夹紧边界")
    func rowTopOriginWithTopMargin() {
        let metrics = ScrollViewportMetrics(
            documentHeight: 2000,
            clipHeight: 600,
            insetTop: 64,
            insetBottom: 80,
            isFlipped: true
        )
        // 中间行：rowMinY 900 - insetTop 64 - topMargin 8 = 828
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 900, rowMaxY: 1100, metrics: metrics, topMargin: 8) == 828)
        // 最顶行：0 - 64 - 8 = -72，夹紧到 -64
        #expect(TranscriptScrollGeometry.rowTopOriginY(rowMinY: 0, rowMaxY: 80, metrics: metrics, topMargin: 8) == -64)
    }

    @Test("行居中对齐按可视安全区中心计算并正确夹紧边界")
    func rowCenterOriginClamping() {
        let metrics = ScrollViewportMetrics(
            documentHeight: 2000,
            clipHeight: 600,
            insetTop: 60,
            insetBottom: 80,
            isFlipped: true
        )
        // 可视安全区中心相对 origin 为 (600 + 60 - 80) / 2 = 290；行中心 1000 -> originY = 710
        #expect(TranscriptScrollGeometry.rowCenterOriginY(rowMinY: 980, rowMaxY: 1020, metrics: metrics) == 710)
        // 顶部附近夹紧到 -insetTop = -60
        #expect(TranscriptScrollGeometry.rowCenterOriginY(rowMinY: 0, rowMaxY: 40, metrics: metrics) == -60)
        // 底部附近夹紧到 2000 - 600 + 80 = 1480
        #expect(TranscriptScrollGeometry.rowCenterOriginY(rowMinY: 1960, rowMaxY: 2000, metrics: metrics) == 1480)
    }

    @Test("键盘升降与底栏增高时按贴底状态补偿偏移并严格夹紧，不越界拉伸")
    func offsetForBottomInsetChange() {
        // 键盘弹出（bottom inset 从 90 增到 402，delta = +312）
        let kbOpen = ScrollViewportMetrics(
            documentHeight: 3000,
            clipHeight: 874,
            insetTop: 116,
            insetBottom: 402,
            isFlipped: true
        )
        // 原本贴底（2216 = 3000 - 874 + 90）：等量上推 +312 到 2528（精确等于新 bottomOriginY）
        #expect(TranscriptScrollGeometry.offsetForBottomInsetChange(
            currentY: 2216,
            deltaBottomInset: 312,
            isFollowingBottom: true,
            metrics: kbOpen
        ) == 2528)

        // 翻看历史期间弹键盘（isFollowingBottom = false）：保持当前阅读位置不乱跳
        #expect(TranscriptScrollGeometry.offsetForBottomInsetChange(
            currentY: 800,
            deltaBottomInset: 312,
            isFollowingBottom: false,
            metrics: kbOpen
        ) == 800)

        // 键盘收起（bottom inset 从 402 降回 90，delta = -312）：只夹紧到新底部 2216，不越界
        let kbClosed = ScrollViewportMetrics(
            documentHeight: 3000,
            clipHeight: 874,
            insetTop: 116,
            insetBottom: 90,
            isFlipped: true
        )
        #expect(TranscriptScrollGeometry.offsetForBottomInsetChange(
            currentY: 2528,
            deltaBottomInset: -312,
            isFollowingBottom: true,
            metrics: kbClosed
        ) == 2216)

        // 短对话不足一屏时弹键盘：不会把偏移拉成越界正值，夹紧在合法上限
        let shortChat = ScrollViewportMetrics(
            documentHeight: 200,
            clipHeight: 874,
            insetTop: 116,
            insetBottom: 402,
            isFlipped: true
        )
        #expect(TranscriptScrollGeometry.offsetForBottomInsetChange(
            currentY: -116,
            deltaBottomInset: 312,
            isFollowingBottom: true,
            metrics: shortChat
        ) == -116)
    }
}
