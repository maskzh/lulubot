import AppKit
import LuluBotCore
import LuluBotDesign
import Observation

/// 「回到底部」按钮的可见状态（只在跨越阈值时变化，按钮单独订阅）
@MainActor
@Observable
final class TranscriptScrollAwayState {
    var isAway = false
}

/// Mac 对话流单一滚动控制器（与 iOS `ChatTranscriptScrollDriver` 同构）：
/// - 共用 `TranscriptScrollEngine` / `TranscriptScrollGeometry` / `ReplyScrollPolicy`
/// - 直控 `NSScrollView` 偏移，动画交给 `TranscriptSmoothScroller`，用户滚动即停
@MainActor
final class TranscriptScrollDriver {
    /// 收到长回复时回复首行距视口顶部的留白
    private static let replyTopMargin: CGFloat = DS.Spacing.md

    let scrollAwayState = TranscriptScrollAwayState()

    private weak var scrollView: NSScrollView?
    private let smoothScroller = TranscriptSmoothScroller()
    private let resolveRow: (String) -> Int?
    private var engine = TranscriptScrollEngine()
    private var activeReplyRowIds: [String] = []
    private var boundsObserver: NSObjectProtocol?
    /// 首次定位完成前，每次布局都贴底（行高落定前内容高度会变）
    private var hasSettledInitialBottom = false

    init(resolveRow: @escaping (String) -> Int?) {
        self.resolveRow = resolveRow
        smoothScroller.onUserScrollBegan = { [weak self] in
            guard let self else { return }
            self.hasSettledInitialBottom = true
            self.activeReplyRowIds = []
            self.engine.beginUserLiveScroll()
        }
        smoothScroller.onUserScrollEnded = { [weak self] in
            self?.engine.endUserLiveScroll()
            self?.syncScrollGeometryToEngine()
        }
    }

    isolated deinit {
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

    var hasAppeared: Bool { engine.hasAppeared }
    /// 当前是否处于底部阅读态（未翻看历史且未远离底部）
    var isPinnedToBottom: Bool {
        if case .followingBottom = engine.mode { return true }
        return !engine.isUserReadingHistory && !engine.isAwayFromBottom
    }

    func attach(_ scrollView: NSScrollView) {
        self.scrollView = scrollView
        smoothScroller.attach(scrollView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        boundsObserver = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification,
            object: scrollView.contentView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncScrollGeometryToEngine() }
        }
    }

    func detach() {
        smoothScroller.detach()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = nil
        scrollView = nil
    }

    /// 首次显示：贴底并开始跟踪
    func handleDidAppear() {
        guard scrollView != nil else { return }
        if !engine.hasAppeared {
            scrollToBottomImmediate()
            engine.markAppeared()
        }
        syncScrollGeometryToEngine()
    }

    /// 视口尺寸或内容变化后：首次定位未完成时继续贴底；原本贴底时保持贴底
    func handleLayout(wasPinnedToBottom: Bool) {
        guard let scrollView else { return }
        engine.updateContainerHeight(scrollView.contentView.bounds.height)
        if !hasSettledInitialBottom || (engine.hasAppeared && wasPinnedToBottom && !engine.isUserLiveScrolling) {
            scrollToBottomImmediate()
        } else {
            syncScrollGeometryToEngine()
        }
    }

    /// 尾部思考 / 子 Agent 面板出现或变高时，仅在原本贴底的前提下跟进到底部
    func followBottomAfterContentGrowth(animated: Bool) {
        guard engine.hasAppeared, !engine.isUserLiveScrolling else { return }
        if animated {
            let action = engine.beginFollowingBottom()
            activeReplyRowIds = []
            syncScrollAway()
            perform(action)
        } else {
            scrollToBottomImmediate()
        }
    }

    /// 发消息、插话、点重试或点「回到底部」：平滑滚到底部
    func scrollToBottom() {
        hasSettledInitialBottom = true
        let action = engine.beginFollowingBottom()
        activeReplyRowIds = []
        syncScrollAway()
        perform(action)
    }

    /// 新回复到达：短回复贴底，长回复对齐回复首行，翻看历史时不打扰
    func handleArrivedReply(_ replyId: String, rowIds: [String], rowHeight: (String) -> CGFloat?) {
        guard engine.hasAppeared, !rowIds.isEmpty, engine.beginArrivedReply(replyId) else { return }
        hasSettledInitialBottom = true
        activeReplyRowIds = rowIds
        let action = engine.resolveReplyScroll(replyId: replyId, rowHeights: rowIds.map(rowHeight), realignIfSameTarget: false)
        syncScrollAway()
        perform(action)
    }

    /// 显式跳到指定行并居中
    func jumpToRow(_ rowId: String) {
        hasSettledInitialBottom = true
        let action = engine.beginJumpToRow(rowId)
        activeReplyRowIds = []
        syncScrollAway()
        perform(action)
    }

    // MARK: - 几何与执行

    private func syncScrollGeometryToEngine() {
        guard let scrollView, let documentView = scrollView.documentView else { return }
        let clip = scrollView.contentView
        let insets = clip.contentInsets
        let visibleHeight = max(0, clip.bounds.height - insets.top - insets.bottom)
        let visibleMinY = clip.bounds.origin.y + insets.top
        let snapshot = ScrollGeometrySnapshot(
            contentHeight: documentView.frame.height,
            visibleMinY: visibleMinY,
            visibleMaxY: visibleMinY + visibleHeight,
            visibleHeight: visibleHeight,
            scrollViewportHeight: visibleHeight
        )
        let action = engine.handleScrollGeometry(snapshot)
        syncScrollAway()
        if action != .none { perform(action) }
    }

    private func scrollToBottomImmediate() {
        guard let scrollView, scrollView.documentView != nil else { return }
        // 数据回填后行高与表格高度需下一次布局才落定：先排好再算底部目标，避免按旧高度滚动后跳底
        scrollView.layoutSubtreeIfNeeded()
        hasSettledInitialBottom = hasSettledInitialBottom || engine.hasAppeared
        _ = smoothScroller.scrollToBottom(animated: false)
        syncScrollGeometryToEngine()
    }

    private func perform(_ action: TranscriptScrollAction) {
        guard let scrollView, let tableView = scrollView.documentView as? NSTableView else { return }
        switch action {
        case .none:
            return
        case .toBottom(let animated):
            _ = smoothScroller.scrollToBottom(animated: animated)
        case .toReplyTop(_, let animated):
            guard let rowId = activeReplyRowIds.first, let row = resolveRow(rowId) else { return }
            _ = smoothScroller.scrollToRowTop(
                location: TranscriptTableRowLocation(rowIndex: row, expectedTotalRows: tableView.numberOfRows),
                topMargin: Self.replyTopMargin,
                animated: animated
            )
        case .toRowCenter(let rowId, let animated):
            guard let row = resolveRow(rowId) else { return }
            let location = TranscriptTableRowLocation(rowIndex: row, expectedTotalRows: tableView.numberOfRows)
            if !smoothScroller.scrollToRowCenter(location: location, animated: animated) {
                // 目标行还没实例化：先滚到附近让表格建出这一行，下一轮再居中
                tableView.scrollRowToVisible(row)
                DispatchQueue.main.async { [weak self] in
                    _ = self?.smoothScroller.scrollToRowCenter(location: location, animated: false)
                }
            }
        }
    }

    private func syncScrollAway() {
        if scrollAwayState.isAway != engine.isAwayFromBottom {
            scrollAwayState.isAway = engine.isAwayFromBottom
        }
    }
}
