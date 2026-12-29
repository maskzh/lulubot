import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 对话刷新基线：记录上次的滚底触发输入；`isInitialLoad` 只同步基线、不重放离线期间的滚底事件
struct TranscriptSyncBaseline: Equatable {
    struct Triggers: Equatable {
        var userMessageAdded = false
        var pendingIncreased = false
        var replyArrived = false
    }

    private(set) var userKey: String?
    private(set) var pendingCount: Int
    private(set) var arrivedReplyId: String?

    init(userKey: String?, pendingCount: Int, arrivedReplyId: String?) {
        self.userKey = userKey
        self.pendingCount = pendingCount
        self.arrivedReplyId = arrivedReplyId
    }

    mutating func consume(
        latestUserKey: String?,
        pendingCount: Int,
        arrivedReplyId: String?,
        isInitialLoad: Bool
    ) -> Triggers {
        defer {
            userKey = latestUserKey
            self.pendingCount = pendingCount
            self.arrivedReplyId = arrivedReplyId
        }
        guard !isInitialLoad else { return Triggers() }
        return Triggers(
            userMessageAdded: latestUserKey != nil && latestUserKey != userKey,
            pendingIncreased: pendingCount > self.pendingCount,
            replyArrived: arrivedReplyId != nil && arrivedReplyId != self.arrivedReplyId
        )
    }
}

/// Mac 原生对话流（与 iOS `ChatTranscriptCollectionController` 同构）：
/// - `NSTableView` 只为可见行建单元格并复用；回复正文用原生 `TranscriptMarkdownView`，其余行托管 `LuluBotDesign` 共享行视图
/// - 行高按宽度测量并缓存，托管行内容自己变高（图片加载、卡片状态）时上报并只刷新该行
/// - 尾部思考态 / 子 Agent、「加载更早」与空状态都是条件行，空闲时不占位
/// - 滚动交给 `TranscriptScrollDriver`（共用 `TranscriptScrollEngine`）
@MainActor
final class TranscriptTableController: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    enum ListItem: Hashable {
        case loadEarlier
        case row(String)
        case tailThinking
        case tailSubagents
        case empty
    }

    /// 单个展示行的渲染快照（仅载荷变化时重配对应单元格并重测行高）
    private struct RowSnapshot: Equatable {
        let row: TranscriptDisplayRow
        let isFirst: Bool
        /// 列表最后一项（其后没有尾行）：底部加列表留白
        var isLast = false
        /// 本行后紧跟的尾行块（仅末行可能有）：末行下外补与尾行上留白平分间距
        var followingWorkingBlock: TranscriptBlock?
        let senderBot: Bot?
        let surface: BotSurface?
        /// 历史归档卡片只读渲染
        let isSurfaceReadOnly: Bool
        let isRowExpanded: Bool
        let language: ResolvedLanguage
        let chatFontSize: ChatFontSize
    }

    /// 尾行的相邻关系：决定它的顶部留白与是否加列表底部留白
    private struct TailLayout: Equatable {
        let previous: TranscriptBlock?
        let isLast: Bool
    }

    /// 用户展开 / 收起时行高变化的动画时长（与 `DS.Motion.standard` 一致）
    private static let rowResizeDuration: TimeInterval = 0.22

    let tableView = TranscriptTableView()
    let ref: ConversationRef
    /// 所属服务器连接（对话模型、镜像与远程文件全部按连接隔离）
    let connection: MacConnection
    var conversationId: String { ref.conversationId }
    let model: BotConversationModel
    private(set) lazy var scrollDriver = TranscriptScrollDriver { [weak self] rowId in
        self?.items.firstIndex(of: .row(rowId))
    }

    private let state: AppState
    private var mirror: EngineMirror { connection.session.mirror }
    private let hoverTracker = ReplyHoverTracker()
    private let highlightTracker = JumpHighlightTracker()
    private let openURLAction: OpenURLAction
    private weak var scrollView: NSScrollView?

    private var items: [ListItem] = []
    private var snapshots: [String: RowSnapshot] = [:]
    /// 行高缓存（按当前列宽，宽度变化时整体清空）
    private var heights: [ListItem: CGFloat] = [:]
    private var measuredWidth: CGFloat = 0
    private var expandedRowIds: Set<String> = []
    /// 下一次刷新由用户展开 / 收起触发，行高变化带动画（流式增长等其他刷新不带）
    private var animatesNextUpdate = false
    /// 尾行渲染输入的上一次快照（思考起始时间、子代理完整状态）与相邻关系
    private var lastThinkingStart: Date?
    private var lastSubagents: [SubagentTerminalInfo] = []
    private var lastTailLayouts: [ListItem: TailLayout] = [:]
    /// 上一次「加载更早」的数量、忙碌状态与语言
    private var lastLoadEarlierCount = 0
    private var lastLoadEarlierLoading = false
    private var lastLoadEarlierLanguage: ResolvedLanguage?
    /// 上一次应用的展示行，用于识别冷缓存回填等正文内容变化（尾部条件行变化不计入）
    private var lastDisplayRows: [TranscriptDisplayRow] = []
    /// 滚底触发判定基线
    private var syncBaseline: TranscriptSyncBaseline
    private var hasScheduledSync = false
    /// 是否正在观察模型变化；脱离窗口时停止，挂载时恢复
    private var isObserving = false
    /// 观察代次：脱离后旧观察回调与待执行刷新校验代次直接忽略，避免重复订阅
    private var observationGeneration: UInt64 = 0
    /// 尚未挂载到共享滚动视图时暂存的跳转目标
    private var pendingJumpTarget: TranscriptJumpTarget?
    /// 回拉更早历史后定位目标消息的异步任务
    private var jumpTask: Task<Void, Never>?
    /// 脱离窗口时视口顶部所在的行与偏移（贴底时为 nil，切回时回到底部）
    private var savedAnchor: VisibleAnchor?
    private lazy var sizingHost: NSHostingController<AnyView> = {
        let host = NSHostingController(rootView: AnyView(EmptyView()))
        host.sizingOptions = []
        return host
    }()

    var isActive: Bool { scrollView != nil }

    init(state: AppState, ref: ConversationRef, connection: MacConnection) {
        self.state = state
        self.ref = ref
        self.connection = connection
        self.model = connection.conversationModels.model(for: ref.conversationId)
        self.openURLAction = ChatTranscriptView.makeOpenURLAction(state: state, connection: connection)
        self.syncBaseline = TranscriptSyncBaseline(
            userKey: model.latestUserKey,
            pendingCount: model.pendingCount,
            arrivedReplyId: model.arrivedReplyId
        )
        super.init()
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        column.maxWidth = .greatestFiniteMagnitude
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = .zero
        tableView.gridStyleMask = []
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.autoresizingMask = [.width]
        tableView.dataSource = self
        tableView.delegate = self
        // 窗口缩放结束：按最终宽度整表重测，贴底时继续贴底
        tableView.onEndLiveResize = { [weak self] in
            guard let self else { return }
            let wasPinned = scrollDriver.isPinnedToBottom
            remeasureAllRows()
            scrollDriver.handleLayout(wasPinnedToBottom: wasPinned)
        }
        apply(isInitialLoad: true)
        startObserving()
        NotificationCenter.default.addObserver(self, selector: #selector(loadAllTurns), name: .debugLoadAllTurns, object: nil)
    }

    // MARK: - 挂载到共享滚动视图

    func attach(to scrollView: NSScrollView) {
        self.scrollView = scrollView
        scrollView.documentView = tableView
        scrollDriver.attach(scrollView)
        widthDidChange()
        // 脱离期间可能错过更新：按首次加载语义同步数据并刷新滚底基线，避免把离线期间的新消息当新发送冲掉历史锚点
        apply(isInitialLoad: true)
        // 换上文档视图时滚动位置已被复位：首次贴底；切回时贴底的回到底部，翻看历史的按离开时的行重新定位（离开期间宽度或内容可能已变）
        if let savedAnchor, scrollDriver.hasAppeared {
            restore(savedAnchor)
            scrollDriver.handleDidAppear()
        } else if scrollDriver.hasAppeared {
            scrollDriver.handleLayout(wasPinnedToBottom: true)
        } else {
            scrollDriver.handleDidAppear()
        }
        markReadIfEligible()
        if let target = pendingJumpTarget {
            pendingJumpTarget = nil
            jump(to: target)
        }
        startObserving()
    }

    func detach() {
        savedAnchor = scrollDriver.isPinnedToBottom ? nil : visibleAnchor()
        jumpTask?.cancel()
        jumpTask = nil
        stopObserving()
        scrollDriver.detach()
        scrollView = nil
    }

    /// 视口尺寸或内容内边距变化（由共享滚动视图的所有者转发）
    func layoutDidChange() {
        let wasPinned = scrollDriver.isPinnedToBottom
        widthDidChange()
        if items.contains(.empty) { tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<items.count)) }
        scrollDriver.handleLayout(wasPinnedToBottom: wasPinned)
    }

    func scrollToBottomFromUserButton() {
        scrollDriver.scrollToBottom()
        if state.unreadCount(for: ref) > 0 {
            state.markRead(ref)
        }
    }

    func jump(to target: TranscriptJumpTarget) {
        guard isActive else {
            pendingJumpTarget = target
            return
        }
        if let resolution = model.revealAndResolveRowId(for: target) {
            finishJump(to: target, resolution: resolution)
            return
        }
        jumpTask?.cancel()
        jumpTask = Task { [weak self] in
            guard let self else { return }
            guard let resolution = await self.model.resolveRowIdIncludingHistory(for: target) else {
                guard !Task.isCancelled, self.isActive else { return }
                self.connection.session.toast = L("未找到该消息", "Message not found")
                return
            }
            guard !Task.isCancelled, self.isActive else { return }
            self.finishJump(to: target, resolution: resolution)
        }
    }

    /// 跳转收尾：必要时展开历史行、滚动居中并闪烁目标消息
    private func finishJump(to target: TranscriptJumpTarget, resolution: (rowId: String, didExpandHistory: Bool)) {
        if resolution.didExpandHistory { apply(isInitialLoad: false) }
        let rowId = model.resolveRowId(for: target) ?? resolution.rowId
        scrollDriver.jumpToRow(rowId)
        highlightTracker.flash(target)
    }

    // MARK: - 观察与合流刷新

    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        observeNextChange()
    }

    private func stopObserving() {
        isObserving = false
        observationGeneration &+= 1
        hasScheduledSync = false
    }

    private func observeNextChange() {
        guard isObserving else { return }
        let generation = observationGeneration
        withObservationTracking {
            _ = model.hiddenCount
            _ = model.hasEarlierMessages
            _ = model.isLoadingEarlier
            _ = model.displayRows
            _ = model.thinkingStartDate
            _ = model.latestUserKey
            _ = model.pendingCount
            _ = model.arrivedReplyId
            _ = mirror.bots
            _ = mirror.threads
            _ = mirror.threadStatuses
            _ = mirror.surfaces
            _ = mirror.subagentsByThread
            _ = state.clientPreferences.chatFontSize
            _ = state.clientPreferences.language
            _ = state.focusedConversation
            _ = state.unreadCount(for: ref)
            _ = scrollDriver.scrollAwayState.isAway
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.scheduleSync()
            }
        }
    }

    private func scheduleSync() {
        guard isObserving, !hasScheduledSync else { return }
        hasScheduledSync = true
        let generation = observationGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isObserving, self.observationGeneration == generation else { return }
            self.hasScheduledSync = false
            self.apply(isInitialLoad: false)
            self.markReadIfEligible()
            self.observeNextChange()
        }
    }

    @objc private func loadAllTurns() {
        model.loadAll()
    }

    /// 前台聚焦、在底部且有未读时才标已读（翻看历史时不误消）
    private func markReadIfEligible() {
        guard isActive,
              state.focusedConversation == ref,
              !scrollDriver.scrollAwayState.isAway,
              state.unreadCount(for: ref) > 0 else { return }
        state.markRead(ref)
    }

    private func apply(isInitialLoad: Bool) {
        let target = mirror.target(for: conversationId)
        let rows = model.displayRows
        let hiddenCount = model.hiddenCount
        let rowContentChanged = rows != lastDisplayRows
        lastDisplayRows = rows
        let language = L10n.resolved
        let chatFontSize = state.clientPreferences.chatFontSize

        var nextItems: [ListItem] = []
        nextItems.reserveCapacity(rows.count + 3)
        var nextSnapshots: [String: RowSnapshot] = Dictionary(minimumCapacity: rows.count)
        if model.hasEarlierMessages { nextItems.append(.loadEarlier) }
        for (index, row) in rows.enumerated() {
            let surfaceId: String? = if case .a2uiSurface(let sid) = row.kind { sid } else { nil }
            let surface = surfaceId.flatMap { model.surface(id: $0) }
            let isRowExpanded: Bool = switch row.kind {
            case .userMessage: expandedRowIds.contains(row.id)
            default: false
            }
            nextSnapshots[row.id] = RowSnapshot(
                row: row,
                isFirst: hiddenCount == 0 && index == 0,
                senderBot: senderBot(for: row),
                surface: surface,
                isSurfaceReadOnly: surfaceId.map { model.isArchivedSurface(id: $0) } ?? false,
                isRowExpanded: isRowExpanded,
                language: language,
                chatFontSize: chatFontSize
            )
            nextItems.append(.row(row.id))
        }

        let subagents = mirror.subagents(forThread: conversationId)
        let thinkingStart = model.thinkingStartDate
        if thinkingStart != nil { nextItems.append(.tailThinking) }
        if !subagents.isEmpty { nextItems.append(.tailSubagents) }
        let hasPendingBlocking = !mirror.pendingBlockingSurfaces(forThread: conversationId).isEmpty
        let isThinking = target != nil && thinkingStart != nil
        if rows.isEmpty, hiddenCount == 0, !isThinking, !hasPendingBlocking {
            nextItems = [.empty]
        }
        // 末项与尾行相邻关系定下来后再比对：末行要加列表底部留白或与尾行平分间距
        if let lastRowIndex = nextItems.lastIndex(where: { if case .row = $0 { true } else { false } }),
           case .row(let lastId) = nextItems[lastRowIndex] {
            if lastRowIndex == nextItems.count - 1 {
                nextSnapshots[lastId]?.isLast = true
            } else if let next = block(for: nextItems[lastRowIndex + 1], in: nextSnapshots), next.role == .working {
                nextSnapshots[lastId]?.followingWorkingBlock = next
            }
        }
        var nextTailLayouts: [ListItem: TailLayout] = [:]
        for (index, item) in nextItems.enumerated() {
            switch item {
            case .tailThinking, .tailSubagents:
                nextTailLayouts[item] = TailLayout(
                    previous: index > 0 ? block(for: nextItems[index - 1], in: nextSnapshots) : nil,
                    isLast: index == nextItems.count - 1
                )
            case .loadEarlier, .row, .empty:
                break
            }
        }

        let wasPinned = scrollDriver.isPinnedToBottom
        let thinkingChanged = thinkingStart != lastThinkingStart
        let subagentsChanged = subagents != lastSubagents
        let tailChanged = thinkingChanged || subagentsChanged
        lastThinkingStart = thinkingStart
        lastSubagents = subagents

        // 载荷变了的行：丢掉旧行高、重配单元格；「加载更早」与尾行只在输入或相邻关系实际变化时重配
        var changedItems = Set<ListItem>()
        for (id, snap) in nextSnapshots where snapshots[id] != snap {
            changedItems.insert(.row(id))
        }
        let isLoadingEarlier = model.isLoadingEarlier
        if model.hasEarlierMessages,
           lastLoadEarlierCount != hiddenCount || lastLoadEarlierLoading != isLoadingEarlier || lastLoadEarlierLanguage != language {
            changedItems.insert(.loadEarlier)
        }
        lastLoadEarlierCount = hiddenCount
        lastLoadEarlierLoading = isLoadingEarlier
        lastLoadEarlierLanguage = language
        if thinkingStart != nil, thinkingChanged || lastTailLayouts[.tailThinking] != nextTailLayouts[.tailThinking] {
            changedItems.insert(.tailThinking)
        }
        if !subagents.isEmpty, subagentsChanged || lastTailLayouts[.tailSubagents] != nextTailLayouts[.tailSubagents] {
            changedItems.insert(.tailSubagents)
        }
        lastTailLayouts = nextTailLayouts
        for item in changedItems { heights[item] = nil }
        snapshots = nextSnapshots

        // 用户主动展开 / 收起：被点的行留在原地、内容向下展开，不因贴底而把它推出视口
        let isUserToggle = animatesNextUpdate
        let anchor = wasPinned && !isUserToggle ? nil : visibleAnchor()
        if nextItems == items {
            if !changedItems.isEmpty {
                let indexes = IndexSet(items.indices.filter { changedItems.contains(items[$0]) })
                if !indexes.isEmpty { reconfigure(indexes, animated: animatesNextUpdate) }
            }
        } else {
            items = nextItems
            tableView.reloadData()
        }
        if let anchor { restore(anchor) }
        animatesNextUpdate = false

        let triggers = syncBaseline.consume(
            latestUserKey: model.latestUserKey,
            pendingCount: model.pendingCount,
            arrivedReplyId: model.arrivedReplyId,
            isInitialLoad: isInitialLoad
        )
        guard !isInitialLoad else { return }
        guard isActive, scrollDriver.hasAppeared else { return }
        if triggers.userMessageAdded || triggers.pendingIncreased {
            scrollDriver.scrollToBottom()
        } else if triggers.replyArrived, let replyId = model.arrivedReplyId {
            let rowIds = rows.filter { $0.scrollReplyId == replyId }.map(\.id)
            scrollDriver.handleArrivedReply(replyId, rowIds: rowIds) { [weak self] id in
                guard let self, let index = self.items.firstIndex(of: .row(id)) else { return nil }
                return self.tableView.rect(ofRow: index).height
            }
        } else if wasPinned, !isUserToggle, tailChanged || rowContentChanged || !changedItems.isEmpty {
            let snapImmediately = TranscriptContentScrollPolicy.shouldSnapToBottomImmediately(
                wasPinnedToBottom: wasPinned,
                rowContentChanged: rowContentChanged
            )
            scrollDriver.followBottomAfterContentGrowth(animated: tailChanged && !snapImmediately)
        }
    }

    // MARK: - 翻看历史时插入内容不跳动

    private struct VisibleAnchor {
        let item: ListItem
        let offsetFromRowTop: CGFloat
    }

    private func visibleAnchor() -> VisibleAnchor? {
        guard let scrollView, !items.isEmpty else { return nil }
        let clip = scrollView.contentView
        let top = clip.bounds.origin.y + clip.contentInsets.top
        let row = tableView.row(at: NSPoint(x: 1, y: max(0, top)))
        guard row >= 0, row < items.count else { return nil }
        return VisibleAnchor(item: items[row], offsetFromRowTop: top - tableView.rect(ofRow: row).minY)
    }

    private func restore(_ anchor: VisibleAnchor) {
        guard let scrollView, let row = items.firstIndex(of: anchor.item) else { return }
        let clip = scrollView.contentView
        let targetY = tableView.rect(ofRow: row).minY + anchor.offsetFromRowTop - clip.contentInsets.top
        guard abs(clip.bounds.origin.y - targetY) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - 行高

    private func widthDidChange() {
        guard let scrollView, let column = tableView.tableColumns.first else { return }
        let visibleWidth = scrollView.contentView.bounds.width
        guard visibleWidth > 0 else { return }
        if abs(tableView.frame.width - visibleWidth) > 0.5 {
            tableView.setFrameSize(NSSize(width: visibleWidth, height: tableView.frame.height))
        }
        if abs(column.width - visibleWidth) > 0.5 { column.width = visibleWidth }
        guard abs(visibleWidth - measuredWidth) > 0.5 else { return }
        let isFirstWidth = measuredWidth == 0
        measuredWidth = visibleWidth
        if isFirstWidth {
            // 宽度未定时不出行，定下来后才整表加载
            heights.removeAll()
            tableView.reloadData()
            return
        }
        // 拖动缩放窗口时只重测可见行（每帧整表重测要量完所有行，会卡顿），松手后再整表重测
        guard tableView.inLiveResize, let visible = Range(tableView.rows(in: tableView.visibleRect)) else {
            remeasureAllRows()
            return
        }
        let indexes = IndexSet(integersIn: visible)
        for index in indexes { heights[items[index]] = nil }
        noteHeights(indexes)
    }

    /// 按当前宽度整表重测
    private func remeasureAllRows() {
        heights.removeAll()
        noteHeights(IndexSet(integersIn: 0..<items.count))
    }

    /// 行高变化不做动画（NSTableView 默认会动画）
    private func noteHeights(_ indexes: IndexSet) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            tableView.noteHeightOfRows(withIndexesChanged: indexes)
        }
    }

    private var contentWidth: CGFloat { TranscriptColumn.width(in: measuredWidth) }

    /// 列表项参与块间距的描述（「加载更早」与空状态不参与）
    private func block(for item: ListItem) -> TranscriptBlock? {
        block(for: item, in: snapshots)
    }

    private func block(for item: ListItem, in snapshots: [String: RowSnapshot]) -> TranscriptBlock? {
        switch item {
        case .row(let id): snapshots[id]?.row.block
        case .tailThinking: .thinking
        case .tailSubagents: .subagents
        case .loadEarlier, .empty: nil
        }
    }

    /// 行的实际外补：末行下外补按尾部留白取一半；末行后紧跟尾行时与尾行上留白平分间距
    private func effectiveRow(for item: ListItem) -> TranscriptDisplayRow? {
        guard case .row(let id) = item, let snap = snapshots[id] else { return nil }
        return snap.row.resolvingTrailing(isLast: snap.isLast, followingWorkingBlock: snap.followingWorkingBlock)
    }

    /// 顶部留白：首项取列表顶部留白的另一半（另一半已写进行上外补），尾行按与上一块的间距外补（测量与显示共用，与 iOS `topMargin` 同一函数）
    private func topPadding(for item: ListItem) -> CGFloat {
        switch item {
        case .loadEarlier:
            return DS.TranscriptGap.listTop
        case .row(let id):
            return snapshots[id]?.isFirst == true ? TranscriptSpacing.splitBottom(DS.TranscriptGap.listTop) : 0
        case .tailThinking, .tailSubagents:
            guard let block = block(for: item), let index = items.firstIndex(of: item) else { return 0 }
            let previous = index > 0 ? self.block(for: items[index - 1]) : nil
            return TranscriptSpacing.topPadding(after: previous, for: block)
        case .empty:
            return 0
        }
    }

    /// 底部留白：末行尾部留白一半已写进行下外补，这里只补另一半；尾行保留整段列表底部留白
    private func bottomInset(for item: ListItem) -> CGFloat {
        switch item {
        case .row(let id):
            guard snapshots[id]?.isLast == true else { return 0 }
            let trailing = TranscriptSpacing.listBottomInset(after: block(for: item))
            return TranscriptSpacing.splitTop(trailing)
        case .tailThinking, .tailSubagents:
            return items.last == item ? TranscriptSpacing.listBottomInset(after: block(for: item)) : 0
        case .loadEarlier, .empty:
            return 0
        }
    }

    private func measure(_ item: ListItem) -> CGFloat {
        let width = contentWidth
        if case .empty = item {
            guard let scrollView else { return 1 }
            let clip = scrollView.contentView
            return max(1, clip.bounds.height - clip.contentInsets.top - clip.contentInsets.bottom)
        }
        if case .row = item, let config = markdownConfiguration(for: item), let row = effectiveRow(for: item) {
            return topPadding(for: item) + row.topPadding + TranscriptMarkdownView.height(for: config, width: width)
                + row.bottomPadding + bottomInset(for: item)
        }
        guard let content = hostedContent(for: item, reportsHeight: false) else { return 1 }
        sizingHost.rootView = AnyView(content.frame(width: width))
        let size = sizingHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return max(1, topPadding(for: item) + ceil(size.height))
    }

    /// 托管行实际渲染高度与缓存不一致（图片加载完、卡片状态变化等）时修正该行
    private func reportRenderedHeight(_ contentHeight: CGFloat, for item: ListItem) {
        guard let index = items.firstIndex(of: item) else { return }
        let height = topPadding(for: item) + ceil(contentHeight)
        guard abs((heights[item] ?? 0) - height) > 0.5 else { return }
        let wasPinned = scrollDriver.isPinnedToBottom
        // 翻看历史时保持视口内容不动（上方的行变高不能把正在看的内容顶走）
        let anchor = wasPinned ? nil : visibleAnchor()
        heights[item] = height
        // 图片加载、流式增长等被动变化
        noteHeights(IndexSet(integer: index))
        if let anchor { restore(anchor) }
        if wasPinned, isActive { scrollDriver.followBottomAfterContentGrowth(animated: false) }
    }

    // MARK: - 行内容

    private func markdownConfiguration(for item: ListItem) -> TranscriptMarkdownView.Configuration? {
        guard case .row(let rowId) = item, let snap = snapshots[rowId],
              let row = effectiveRow(for: item), case .replyMarkdown(_, let markdown) = row.kind else { return nil }
        return .init(
            markdown: markdown,
            chatFontSize: snap.chatFontSize,
            proactiveBar: row.proactiveBar,
            outerTopPadding: row.topPadding,
            outerBottomPadding: row.bottomPadding,
            homeDirectory: connection.session.remoteFiles.homeDirectory
        )
    }

    private func hostedContent(for item: ListItem, reportsHeight: Bool) -> AnyView? {
        let view: AnyView
        switch item {
        case .loadEarlier:
            view = AnyView(LoadEarlierButton(hiddenCount: model.hiddenCount, isLoading: model.isLoadingEarlier) { [weak self] in self?.model.loadMore() })
        case .row(let id):
            guard let snap = snapshots[id], let row = effectiveRow(for: item) else { return nil }
            view = AnyView(rowView(snap, row: row))
        case .tailThinking:
            guard let bot = mirror.target(for: conversationId)?.bot,
                  let startedAt = model.thinkingStartDate else { return nil }
            view = AnyView(AssistantThinkingView(state: state, connection: connection, bot: bot, threadId: conversationId, startedAt: startedAt))
        case .tailSubagents:
            guard let bot = mirror.target(for: conversationId)?.bot else { return nil }
            view = AnyView(SubagentPanel(state: state, connection: connection, bot: bot, threadId: conversationId))
        case .empty:
            guard let target = mirror.target(for: conversationId) else { return nil }
            view = AnyView(TranscriptEmptyState(state: state, connection: connection, target: target))
        }
        let environment = view
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, bottomInset(for: item))
            .environment(\.openURL, openURLAction)
            .environment(\.fileLocationActions, ChatTranscriptView.fileLocationActions(remoteFiles: connection.session.remoteFiles))
            .environment(\.remoteFiles, connection.session.remoteFiles)
            .environment(\.artifactURLResolver, ArtifactURLResolver { [session = connection.session] reference in
                session.resolveArtifactHTTPURL(for: reference)
            })
            .environment(\.artifactMetaProvider, ArtifactMetaProvider { [mirror = connection.session.mirror] id in
                mirror.artifact(id: id)
            })
            .environment(\.artifactServerId, connection.id)
            .environment(\.chatFontSize, state.clientPreferences.chatFontSize)
        guard reportsHeight else { return AnyView(environment) }
        return AnyView(environment.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
            self?.reportRenderedHeight(height, for: item)
        })
    }

    private func rowView(_ snap: RowSnapshot, row: TranscriptDisplayRow) -> some View {
        FlatTranscriptRowView(
            row: row,
            senderBot: snap.senderBot,
            surface: snap.surface,
            isSurfaceReadOnly: snap.isSurfaceReadOnly,
            language: snap.language,
            chatFontSize: snap.chatFontSize,
            isRowExpanded: snap.isRowExpanded,
            hoverTracker: hoverTracker,
            highlightTracker: highlightTracker,
            onToggleRowExpanded: { [weak self] in self?.toggleRowExpanded($0) },
            onRetryTask: { [weak self] in self?.state.retryTask($0, on: self?.connection) },
            onQuoteMessage: { [weak self] taskId, source, followUpId, text in
                guard let self else { return }
                self.state.quoteMessage(taskId: taskId, source: source, followUpId: followUpId, text: text, for: self.ref)
            },
            onJumpToTarget: { [weak self] in self?.jump(to: $0) },
            onMissingFile: { [weak self] title in
                self?.connection.session.toast = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted")
            },
            onSurfaceAction: { [weak self] surface, name, context, data in
                self?.state.submitSurfaceAction(surface, actionName: name, context: context, data: data, on: self?.connection)
            }
        )
        .equatable()
    }

    private func toggleRowExpanded(_ rowId: String) {
        if expandedRowIds.remove(rowId) == nil { expandedRowIds.insert(rowId) }
        animatesNextUpdate = true
        apply(isInitialLoad: false)
    }

    /// 就地更新已显示的单元格（与 iOS `reconfigureItems` 一致）：SwiftUI 行内部的状态与过渡得以保留，行高随后跟上
    private func reconfigure(_ indexes: IndexSet, animated: Bool) {
        for row in indexes {
            guard let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
            if !configure(cell, for: items[row]) {
                // 行类型变了（如正文与图片互换），换一个单元格
                tableView.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
            }
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? Self.rowResizeDuration : 0
            tableView.noteHeightOfRows(withIndexesChanged: indexes)
        }
    }

    private func senderBot(for row: TranscriptDisplayRow) -> Bot? {
        switch row.kind {
        case .botPill(let senderId, _, _):
            mirror.bots.first { $0.id == senderId }
        case .notice(let task):
            task.senderBotId.flatMap { senderId in mirror.bots.first { $0.id == senderId } }
        default:
            nil
        }
    }

    // MARK: - NSTableView

    func numberOfRows(in _: NSTableView) -> Int { measuredWidth > 0 ? items.count : 0 }

    func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat {
        let item = items[row]
        if let cached = heights[item] { return cached }
        let height = measure(item)
        heights[item] = height
        return height
    }

    func tableView(_: NSTableView, shouldSelectRow _: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let item = items[row]
        let cell: NSView = if usesMarkdownCell(item) {
            tableView.makeView(withIdentifier: MarkdownRowCell.identifier, owner: nil) as? MarkdownRowCell ?? MarkdownRowCell()
        } else {
            tableView.makeView(withIdentifier: HostedRowCell.identifier, owner: nil) as? HostedRowCell ?? HostedRowCell()
        }
        configure(cell, for: item)
        return cell
    }

    private func usesMarkdownCell(_ item: ListItem) -> Bool {
        markdownConfiguration(for: item) != nil
    }

    /// 把行内容配置到单元格上；单元格类型与行不匹配时返回 false
    @discardableResult
    private func configure(_ cell: NSView, for item: ListItem) -> Bool {
        if case .row(let id) = item, let config = markdownConfiguration(for: item), let snap = snapshots[id], let row = effectiveRow(for: item) {
            guard let cell = cell as? MarkdownRowCell else { return false }
            cell.markdownView.configure(config)
            cell.markdownView.onOpenURL = { [weak self] url in self?.openURLAction(url) }
            cell.topPadding = topPadding(for: item)
            cell.blockTopPadding = row.topPadding
            cell.blockBottomPadding = row.bottomPadding
            cell.bottomMargin = bottomInset(for: item)
            let replyId = snap.row.kind.replyId
            cell.onHover = { [weak self] hovering in
                guard let replyId else { return }
                self?.hoverTracker.setHovering(hovering, rowId: id, replyId: replyId)
            }
            return true
        }
        guard let cell = cell as? HostedRowCell else { return false }
        cell.host.rootView = hostedContent(for: item, reportsHeight: true) ?? AnyView(EmptyView())
        cell.topPadding = topPadding(for: item)
        return true
    }
}
