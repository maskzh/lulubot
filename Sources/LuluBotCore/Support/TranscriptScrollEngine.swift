import CoreGraphics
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
        let scrolledUp = previous.map { snapshot.visibleMinY < $0.visibleMinY - Self.userScrollUpTolerance } ?? false

        switch mode {
        case .followingBottom:
            if scrolledUp && away {
                mode = .idle
                isAwayFromBottom = true
                isUserReadingHistory = true
                return .none
            }
            isAwayFromBottom = false
            isUserReadingHistory = false
            return contentGrew ? .toBottom(animated: true) : .none

        case .followingReply(_, let lastTarget):
            if scrolledUp && away && lastTarget == .bottom {
                mode = .idle
                isAwayFromBottom = true
                isUserReadingHistory = true
                return .none
            }
            isAwayFromBottom = away
            if contentGrew && lastTarget == .bottom {
                return .toBottom(animated: true)
            }
            return .none

        case .idle:
            if !away {
                isAwayFromBottom = false
                isUserReadingHistory = false
            } else {
                isAwayFromBottom = true
                // 仅在用户主动向上滚动时才判定为翻看历史，避免底部新内容（如冷缓存占位回复）撑高被误判
                if scrolledUp {
                    isUserReadingHistory = true
                }
            }
            return .none
        }
    }

    /// 跟随窗口到期后结束自动跟踪；若停留在长回复顶部（远离底部），同步标记为远离底部阅读态
    public mutating func endFollowWindow() {
        switch mode {
        case .idle:
            return
        case .followingBottom:
            mode = .idle
        case .followingReply:
            mode = .idle
            if isAwayFromBottom {
                isUserReadingHistory = true
            }
        }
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
        if detectsArrival, let latestReplyId, latestReplyId != latestReplyItemId {
            awaitingReplyId = latestReplyId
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
