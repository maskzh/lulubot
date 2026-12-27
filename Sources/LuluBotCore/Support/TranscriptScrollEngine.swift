import Foundation

/// 滚动容器单帧几何快照（由单次 onScrollGeometryChange 原子采样，消除多回调竞态）
public struct ScrollGeometrySnapshot: Equatable, Sendable {
    public let contentHeight: CGFloat
    public let visibleMinY: CGFloat
    public let visibleMaxY: CGFloat
    public let visibleHeight: CGFloat
    /// 滚动容器扣除内容内边距后的净可视高度（containerSize.height - contentInsets.top - contentInsets.bottom）
    public let scrollViewportHeight: CGFloat

    public init(
        contentHeight: CGFloat,
        visibleMinY: CGFloat,
        visibleMaxY: CGFloat,
        visibleHeight: CGFloat,
        scrollViewportHeight: CGFloat
    ) {
        self.contentHeight = contentHeight
        self.visibleMinY = visibleMinY
        self.visibleMaxY = visibleMaxY
        self.visibleHeight = visibleHeight
        self.scrollViewportHeight = scrollViewportHeight
    }
}

/// 统一滚动引擎输出的具体滚动指令
public enum TranscriptScrollAction: Equatable, Sendable {
    case none
    case toBottom(animated: Bool)
    case toReplyTop(replyId: String, animated: Bool)
    case toRowCenter(rowId: String, animated: Bool)
}

/// 对话流统一滚动状态机（单一真相源）：
/// 统一协调首次定位、发送/重试（含 loading 异步布局补滚）、用户翻看历史、以及新回复到达后的智能滚动。
public struct TranscriptScrollEngine: Sendable {
    /// 距离底部超过该阈值时显示「回到底部」按钮并判定远离底部
    public static let defaultJumpButtonThreshold: CGFloat = 120
    /// 判定用户主动向上滚动的最小位移，过滤浮点与布局微抖动
    public static let userScrollUpTolerance: CGFloat = 2
    /// 判定内容高度增长的最小增量，过滤浮点微抖动
    public static let contentGrowthTolerance: CGFloat = 1

    public enum Mode: Equatable, Sendable {
        case idle
        case followingBottom
        case followingReply(replyId: String, lastTarget: ReplyScrollTarget?)
    }

    public let jumpButtonThreshold: CGFloat

    public private(set) var mode: Mode = .idle
    public private(set) var hasAppeared = false
    /// 是否远离底部（仅控制「回到底部」浮层按钮显示）
    public private(set) var isAwayFromBottom = false
    /// 用户是否正在翻看历史（控制新回复到达时是否打扰用户）
    public private(set) var isUserReadingHistory = false
    /// 用户是否正处于滚轮/触控板实时滚动会话中
    public private(set) var isUserLiveScrolling = false
    /// 来自容器 `.onGeometryChange` 的非零兜底高度
    public private(set) var containerHeight: CGFloat = 0
    /// 最近一次滚动几何快照
    public private(set) var lastSnapshot: ScrollGeometrySnapshot?

    public init(jumpButtonThreshold: CGFloat = defaultJumpButtonThreshold) {
        self.jumpButtonThreshold = jumpButtonThreshold
    }

    /// 有效视口高度：优先取滚动几何扣除内边距后的精准净高，其次取 visibleHeight，最后回退容器高度
    public var effectiveViewportHeight: CGFloat {
        if let snapshot = lastSnapshot {
            if snapshot.scrollViewportHeight.isFinite, snapshot.scrollViewportHeight > 0 {
                return snapshot.scrollViewportHeight
            }
            if snapshot.visibleHeight.isFinite, snapshot.visibleHeight > 0 {
                return snapshot.visibleHeight
            }
        }
        if containerHeight.isFinite, containerHeight > 0 {
            return containerHeight
        }
        return 0
    }

    /// 标记视图已完成首次贴底出现
    public mutating func markAppeared() {
        hasAppeared = true
    }

    /// 更新容器布局高度（来自 `.onGeometryChange`，窗口首次显示未滚动前即可提供非零高度）
    public mutating func updateContainerHeight(_ height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        containerHeight = height
    }

    /// 主动跟随底部（发送消息、点击重试、点击「回到底部」按钮）
    public mutating func beginFollowingBottom() -> TranscriptScrollAction {
        mode = .followingBottom
        isAwayFromBottom = false
        isUserReadingHistory = false
        return .toBottom(animated: true)
    }

    /// 显式跳转定位到指定行（点击回复引用标签或 `.quote` 胶囊）：
    /// 立即结束底部 / 回复自动跟随，防止跳过去后又被拉回底部；跳转后若远离底部则保持历史阅读态。
    public mutating func beginJumpToRow(_ rowId: String) -> TranscriptScrollAction {
        mode = .idle
        isUserReadingHistory = true
        return .toRowCenter(rowId: rowId, animated: true)
    }

    /// 新回复预编译完成到达：若用户未在翻看历史，则切入回复跟踪模式并返回 true
    public mutating func beginArrivedReply(_ replyId: String) -> Bool {
        if case .followingBottom = mode {
            mode = .idle
        }
        guard hasAppeared, !isUserReadingHistory else { return false }
        mode = .followingReply(replyId: replyId, lastTarget: nil)
        return true
    }

    /// 按当前行高与有效视口高度计算并更新回复滚动指令
    public mutating func resolveReplyScroll(
        replyId: String,
        rowHeights: [CGFloat?],
        realignIfSameTarget: Bool = false
    ) -> TranscriptScrollAction {
        guard case .followingReply(let activeId, let lastTarget) = mode, activeId == replyId else {
            return .none
        }
        guard let target = ReplyScrollPolicy.target(
            rowHeights: rowHeights,
            viewportHeight: effectiveViewportHeight
        ) else {
            return .none
        }
        let shouldScroll = lastTarget == nil || lastTarget != target || realignIfSameTarget
        mode = .followingReply(replyId: replyId, lastTarget: target)
        guard shouldScroll else { return .none }
        switch target {
        case .bottom:
            return .toBottom(animated: true)
        case .replyTop:
            return .toReplyTop(replyId: replyId, animated: true)
        }
    }

    /// 处理单帧滚动几何变化，原子维护远离底部、翻看历史与异步高度落定补滚
    public mutating func handleScrollGeometry(_ snapshot: ScrollGeometrySnapshot) -> TranscriptScrollAction {
        let previous = lastSnapshot
        lastSnapshot = snapshot
        guard hasAppeared else { return .none }

        let overflow = snapshot.contentHeight - snapshot.visibleHeight
        let distanceFromBottom = overflow > Self.contentGrowthTolerance
            ? max(0, snapshot.contentHeight - snapshot.visibleMaxY)
            : 0
        let away = distanceFromBottom > jumpButtonThreshold
        let contentGrew = previous.map { snapshot.contentHeight > $0.contentHeight + Self.contentGrowthTolerance } ?? false
        let contentChanged = previous.map { abs(snapshot.contentHeight - $0.contentHeight) > Self.contentGrowthTolerance } ?? false
        let scrolledUp = previous.map { snapshot.visibleMinY < $0.visibleMinY - Self.userScrollUpTolerance } ?? false
        // 仅在实时手势滚动或内容高度未变时才把 visibleMinY 上移判定为用户主动上滚，避免移除思考态等布局重排触发误判
        let userScrolledUp = scrolledUp && (isUserLiveScrolling || !contentChanged)

        switch mode {
        case .followingBottom:
            if userScrolledUp && away {
                mode = .idle
                isAwayFromBottom = true
                isUserReadingHistory = true
                return .none
            }
            isAwayFromBottom = false
            isUserReadingHistory = false
            return contentGrew ? .toBottom(animated: true) : .none

        case .followingReply(let activeId, let lastTarget):
            if userScrolledUp && away && lastTarget == .bottom {
                mode = .idle
                isAwayFromBottom = true
                isUserReadingHistory = true
                return .none
            }
            isAwayFromBottom = away
            if contentGrew {
                switch lastTarget {
                case .bottom:
                    return .toBottom(animated: true)
                case .replyTop:
                    return .toReplyTop(replyId: activeId, animated: true)
                case nil:
                    return .none
                }
            }
            return .none

        case .idle:
            if !away {
                isAwayFromBottom = false
                isUserReadingHistory = false
            } else {
                isAwayFromBottom = true
                if userScrolledUp {
                    isUserReadingHistory = true
                }
            }
            return .none
        }
    }

    /// 用户主动触发滚动（如滚轮/触控板）时立即结束程序自动跟随，避免动画把用户拉回
    public mutating func interruptByUserScroll() {
        switch mode {
        case .idle:
            return
        case .followingBottom, .followingReply:
            mode = .idle
        }
    }

    /// 滚轮/触控板实时滚动开始：标记手势滚动状态并打断程序自动跟随
    public mutating func beginUserLiveScroll() {
        isUserLiveScrolling = true
        interruptByUserScroll()
    }

    /// 滚轮/触控板实时滚动结束
    public mutating func endUserLiveScroll() {
        isUserLiveScrolling = false
    }

    /// 跟随窗口到期后结束自动跟踪；若停留在长回复顶部（远离底部），同步标记为远离底部阅读态
    public mutating func endFollowWindow() {
        switch mode {
        case .idle:
            return
        case .followingBottom:
            mode = .idle
        case .followingReply(_, let lastTarget):
            mode = .idle
            if lastTarget == .replyTop && isAwayFromBottom {
                isUserReadingHistory = true
            }
        }
    }
}

/// 滚动视图的几何输入参数（纯值类型，便于精确计算目标 origin 并做单元测试）
public struct ScrollViewportMetrics: Equatable, Sendable {
    public let documentHeight: CGFloat
    public let clipHeight: CGFloat
    public let insetTop: CGFloat
    public let insetBottom: CGFloat
    public let isFlipped: Bool

    public init(
        documentHeight: CGFloat,
        clipHeight: CGFloat,
        insetTop: CGFloat = 0,
        insetBottom: CGFloat = 0,
        isFlipped: Bool = true
    ) {
        self.documentHeight = documentHeight
        self.clipHeight = clipHeight
        self.insetTop = insetTop
        self.insetBottom = insetBottom
        self.isFlipped = isFlipped
    }
}

/// 原生 NSScrollView 坐标计算与动画去重辅助逻辑（零 AppKit 依赖）
public enum TranscriptScrollGeometry {
    /// 判定“已在目标位置”或“正在向同一目标滚动”的坐标容差（pt）
    public static let defaultTargetTolerance: CGFloat = 1

    /// 计算合法的 clipView bounds.origin.y 范围（自动兼容翻转与非翻转坐标系及上下安全区）
    public static func originRange(for metrics: ScrollViewportMetrics) -> ClosedRange<CGFloat>? {
        guard metrics.documentHeight.isFinite, metrics.documentHeight >= 0,
              metrics.clipHeight.isFinite, metrics.clipHeight > 0,
              metrics.insetTop.isFinite, metrics.insetBottom.isFinite else {
            return nil
        }
        if metrics.isFlipped {
            let minY = -metrics.insetTop
            let maxY = max(minY, metrics.documentHeight - metrics.clipHeight + metrics.insetBottom)
            return minY...maxY
        } else {
            let minY = -metrics.insetBottom
            let maxY = max(minY, metrics.documentHeight - metrics.clipHeight + metrics.insetTop)
            return minY...maxY
        }
    }

    /// 将任意纵坐标夹紧在合法滚动范围内
    public static func clampOriginY(_ y: CGFloat, for metrics: ScrollViewportMetrics) -> CGFloat? {
        guard y.isFinite, let range = originRange(for: metrics) else { return nil }
        return min(max(y, range.lowerBound), range.upperBound)
    }

    /// 计算滚到底部时的目标 bounds.origin.y（含 bottom inset 与短内容夹紧）
    public static func bottomOriginY(for metrics: ScrollViewportMetrics) -> CGFloat? {
        guard let range = originRange(for: metrics) else { return nil }
        return metrics.isFlipped ? range.upperBound : range.lowerBound
    }

    /// 计算将指定行顶部对齐视口顶部安全区下沿时的目标 bounds.origin.y（含 top inset、可选上留白与边界夹紧）
    public static func rowTopOriginY(
        rowMinY: CGFloat,
        rowMaxY: CGFloat,
        metrics: ScrollViewportMetrics,
        topMargin: CGFloat = 0
    ) -> CGFloat? {
        guard rowMinY.isFinite, rowMaxY.isFinite, topMargin.isFinite, topMargin >= 0,
              let range = originRange(for: metrics) else {
            return nil
        }
        let rawY: CGFloat
        if metrics.isFlipped {
            rawY = rowMinY - metrics.insetTop - topMargin
        } else {
            rawY = rowMaxY - (metrics.clipHeight - metrics.insetTop - topMargin)
        }
        return min(max(rawY, range.lowerBound), range.upperBound)
    }

    /// 计算将指定行垂直居中到可视安全区时的目标 bounds.origin.y（扣除上下 inset 并夹紧边界）
    public static func rowCenterOriginY(
        rowMinY: CGFloat,
        rowMaxY: CGFloat,
        metrics: ScrollViewportMetrics
    ) -> CGFloat? {
        guard rowMinY.isFinite, rowMaxY.isFinite,
              let range = originRange(for: metrics) else {
            return nil
        }
        let rowMidY = (rowMinY + rowMaxY) / 2
        let rawY: CGFloat
        if metrics.isFlipped {
            rawY = rowMidY - (metrics.clipHeight + metrics.insetTop - metrics.insetBottom) / 2
        } else {
            rawY = rowMidY - (metrics.clipHeight + metrics.insetBottom - metrics.insetTop) / 2
        }
        return min(max(rawY, range.lowerBound), range.upperBound)
    }

    /// 底部内边距变化（如键盘升降、底栏高度变化）时计算夹紧后的目标纵坐标；
    /// 仅在贴底且底部内边距增大时同步上推内容，其余情况只夹紧在合法滚动范围内防止越界拉伸
    public static func offsetForBottomInsetChange(
        currentY: CGFloat,
        deltaBottomInset: CGFloat,
        isFollowingBottom: Bool,
        metrics: ScrollViewportMetrics
    ) -> CGFloat? {
        guard currentY.isFinite, deltaBottomInset.isFinite,
              let range = originRange(for: metrics) else {
            return nil
        }
        let rawY = (isFollowingBottom && deltaBottomInset > 0)
            ? (currentY + deltaBottomInset)
            : currentY
        return min(max(rawY, range.lowerBound), range.upperBound)
    }

    /// 判断是否应跳过本次平滑滚动动画：
    /// - 若已有进行中的动画且目标一致（误差在容差内），跳过以避免跟随窗口内反复重置动画导致抖动；
    /// - 若当前无动画且已停在目标位置（误差在容差内），跳过无意义动画。
    public static func shouldSkipAnimation(
        currentY: CGFloat,
        targetY: CGFloat,
        activeTargetY: CGFloat?,
        tolerance: CGFloat = defaultTargetTolerance
    ) -> Bool {
        guard currentY.isFinite, targetY.isFinite, tolerance >= 0 else { return false }
        if let activeTargetY, activeTargetY.isFinite {
            return abs(activeTargetY - targetY) <= tolerance
        }
        return abs(currentY - targetY) <= tolerance
    }
}

/// 对话流展示行数据变化后的跟底判定（Mac 与 iOS 共用）
public enum TranscriptContentScrollPolicy {
    /// 原本贴底且正文展示行发生变化（如冷缓存异步回填、行高落定）时必须无动画瞬时贴底，
    /// 避免内容高度骤增后停在中途或带动画滚动，产生肉眼可见的滚动过程
    public static func shouldSnapToBottomImmediately(
        wasPinnedToBottom: Bool,
        rowContentChanged: Bool
    ) -> Bool {
        wasPinnedToBottom && rowContentChanged
    }
}

/// 追踪新回复到达与预编译完成后的发布时机（纯逻辑，供 BotConversationModel 使用与单测）
public struct ReplyArrivalTracker: Sendable {
    /// 是否已完成首次任务列表载入（首次载入历史不视为新回复到达）
    private var hasLoadedInitialTasks = false
    /// 时间线中最近一次看到的最后一条回复 ID
    private var latestReplyItemId: String?
    /// 已检测到到达、等待后台预编译完成后发布的回复 ID
    public private(set) var awaitingReplyId: String?
    /// 最近一次已发布的新到达回复 ID
    public private(set) var arrivedReplyId: String?

    public init() {}

    /// 记录一次任务更新是否应检测新回复到达（首次载入即使为空也会标记为已初始化）
    public mutating func consumeDetectsArrival() -> Bool {
        let detects = hasLoadedInitialTasks
        hasLoadedInitialTasks = true
        return detects
    }

    /// 根据当前时间线的最后一条回复 ID 更新待发布状态
    public mutating func recordTimeline(latestReplyId: String?, detectsArrival: Bool) {
        if let latestReplyId {
            if detectsArrival, latestReplyId != latestReplyItemId {
                awaitingReplyId = latestReplyId
            }
        } else {
            // 会话清空或已无任何回复时清理未发布的待到达记录，避免后续误发布已删除的回复 ID
            awaitingReplyId = nil
        }
        latestReplyItemId = latestReplyId
    }

    /// 当待发布回复不在后台预编译集合中时正式发布；返回本次新发布的回复 ID（未发布返回 nil）
    @discardableResult
    public mutating func publishIfReady(pendingItemIds: Set<String>) -> String? {
        guard let id = awaitingReplyId, !pendingItemIds.contains(id) else { return nil }
        awaitingReplyId = nil
        arrivedReplyId = id
        return id
    }
}
