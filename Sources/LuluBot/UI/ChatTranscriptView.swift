import AppKit
import LuluBotClient
import LuluBotCore
import Observation
import LuluBotDesign
import SwiftUI

/// 高性能对话记录（主窗口与 Bot 独立窗口共用同一套实现）：
/// - 数据源走按 Bot 隔离的 `BotConversationModel`（后台预编译 Markdown、附件、图片头尺寸与文件属性，并展平为细粒度块行）
/// - 滚动容器走 macOS 原生 SwiftUI `List`（底层 NSTableView 复用池），按块增量实例化，100% 保留系统原生 `safeAreaBar` 软边缘模糊虚化
/// - 拆分独立模块：行内子组件（ChatTranscriptComponents）、用户气泡（SentMessageBubbleView）、思考与子 Agent 面板（SubagentActivityView）、交互卡片（BotInteractionCards）
struct ChatTranscriptView: View, Equatable {
    let state: AppState
    /// 对话对象（单聊 Bot 或群聊），对话模型按会话 id 取
    let target: ChatTarget
    /// 会话前台可见性闸门（nil 表示始终可见，如独立窗口）
    var activityGate: ConversationActivityGate? = nil

    /// 对话内容的最大阅读宽度（与输入框共用 WindowLayout.maxContentWidth）
    static var readableWidth: CGFloat { WindowLayout.maxContentWidth }

    /// 全局复用的 Mac 文件操作环境实例（Equatable 稳定身份，避免每次重绘击穿子视图隔离）
    static let fileLocationActions = FileLocationActions(
        open: { RemoteFiles.shared.open($0) },
        reveal: { RemoteFiles.shared.reveal($0) }
    )

    nonisolated static func == (lhs: ChatTranscriptView, rhs: ChatTranscriptView) -> Bool {
        lhs.state === rhs.state
            && lhs.target == rhs.target
            && lhs.activityGate === rhs.activityGate
    }

    var body: some View {
        let model = state.conversationModel(for: target.id)
        ChatTranscriptBody(state: state, target: target, model: model)
            .id(target.id)
            .environment(\.conversationActivityGate, activityGate)
    }

    /// 构造与 AppState 绑定的稳定 OpenURLAction（外层容器按生命周期只创建一次并注入 Environment）
    static func makeOpenURLAction(state: AppState) -> OpenURLAction {
        OpenURLAction { url in
            handleOpenURL(url, state: state)
        }
    }

    /// 统一处理对话流中的链接点击：artifact:// 或 /a/... 走内置沙箱预览窗口，file:// 走 Quick Look / Finder，其余交系统默认打开
    private static func handleOpenURL(_ url: URL, state: AppState) -> OpenURLAction.Result {
        if let artifact = ArtifactReference.parse(url),
           let httpURL = state.session.resolveArtifactHTTPURL(for: artifact) {
            ArtifactWindowController.shared.open(
                reference: artifact,
                url: httpURL,
                externalURL: state.session.resolveArtifactExternalURL(for: artifact)
            )
            return .handled
        }
        guard url.isFileURL else {
            return .systemAction
        }
        if RemoteFiles.shared.isRemote {
            QuickLookPresenter.shared.preview(url: url)
            return .handled
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            let name = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
            state.statusBanner = L("「\(name)」不存在或已移动", "\"\(name)\" does not exist or was moved")
            return .handled
        }
        if isDirectory.boolValue {
            NSWorkspace.shared.open(url)
        } else {
            QuickLookPresenter.shared.preview(url: url)
        }
        return .handled
    }
}

/// 隔离「回到底部」按钮的可见状态，跨越阈值时只动画该浮层按钮，List 本体零重算
@MainActor
@Observable
private final class ScrollAwayState {
    var isAway = false
}

/// 对话流统一滚动协调器：封装 `TranscriptScrollEngine`，统一管理首次定位、发送/重试（含 loading 异步高度落定）、
/// 远离底部判定与新回复智能滚动，不参与视图渲染，读写零触发 List 重算
@MainActor
private final class TranscriptScrollController {
    /// 发送消息/新回复后跟踪异步行高布局落定的窗口时长
    private static let followWindow: Duration = .milliseconds(450)
    /// 首次打开后跟随行高落定持续贴底的时长
    private static let appearSettleWindow: TimeInterval = 0.8
    /// 行高缓存上限，避免极长对话无限增长
    private static let maxCachedRowHeights = 512

    private var engine = TranscriptScrollEngine()
    private let smoothScroller = TranscriptSmoothScroller()
    private var rowHeights: [String: CGFloat] = [:]
    private var activeReplyRowIds: [String] = []
    private var rowLocationProvider: ((String) -> TranscriptTableRowLocation?)?
    private var scheduledBottomScroll = false
    /// 首次打开后持续贴底的截止时间（用户滚动或过期后清空）
    private var appearSettleDeadline: Date?
    private var scheduledAppearSettle = false
    private var scheduledReplyResolve = false
    private var pendingRealignIfSameTarget = false
    private var expireTask: Task<Void, Never>?
    /// 显式跳转代际编号，用于取消被用户滚动或新指令取代的延迟微调
    private var jumpGeneration: UInt64 = 0

    init() {
        smoothScroller.onUserScrollBegan = { [weak self] in
            guard let self else { return }
            self.expireTask?.cancel()
            self.expireTask = nil
            self.activeReplyRowIds = []
            self.jumpGeneration &+= 1
            self.appearSettleDeadline = nil
            self.engine.beginUserLiveScroll()
        }
        smoothScroller.onUserScrollEnded = { [weak self] in
            self?.engine.endUserLiveScroll()
        }
    }

    func attachScrollView(_ scrollView: NSScrollView) {
        smoothScroller.attach(scrollView)
    }

    /// 切换底层 NSScrollView 原生隐藏状态（保活会话切入后台时零拔插隐藏，切回前台时零延迟恢复）
    func setScrollViewActive(_ isActive: Bool) {
        smoothScroller.setScrollViewHidden(!isActive)
    }

    func handleAppear(proxy: ScrollViewProxy, bottomAnchorId: String) {
        guard !engine.hasAppeared else { return }
        proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
            self.engine.markAppeared()
        }
        // 长回复、群聊气泡等高行的实际高度晚于首次定位才落定：这段时间内每次行高落定都再贴底（用户开始滚动即停止）
        appearSettleDeadline = Date().addingTimeInterval(Self.appearSettleWindow)
    }

    /// 首次打开后的行高落定期内，合并同一帧的多次行高变化，只贴底一次
    private func settleToBottomAfterAppear(proxy: ScrollViewProxy, bottomAnchorId: String) {
        guard let deadline = appearSettleDeadline, Date() < deadline, !engine.isUserLiveScrolling else {
            appearSettleDeadline = nil
            return
        }
        guard !scheduledAppearSettle else { return }
        scheduledAppearSettle = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledAppearSettle = false
            guard self.appearSettleDeadline != nil else { return }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        }
    }

    func updateContainerHeight(_ height: CGFloat) {
        engine.updateContainerHeight(height)
    }

    func updateRowHeight(
        _ height: CGFloat,
        for rowId: String,
        replyId: String?,
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        if rowHeights.count >= Self.maxCachedRowHeights, rowHeights[rowId] == nil {
            rowHeights.removeAll(keepingCapacity: true)
        }
        rowHeights[rowId] = height
        settleToBottomAfterAppear(proxy: proxy, bottomAnchorId: bottomAnchorId)

        guard let replyId,
              case .followingReply(let activeId, _) = engine.mode,
              activeId == replyId else { return }
        scheduleReplyResolve(
            realignIfSameTarget: true,
            scrollAway: scrollAway,
            proxy: proxy,
            bottomAnchorId: bottomAnchorId
        )
    }

    func handleScrollGeometry(
        _ snapshot: ScrollGeometrySnapshot,
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        let action = engine.handleScrollGeometry(snapshot)
        syncScrollAway(scrollAway)
        if action != .none {
            restartFollowWindow(scrollAway: scrollAway)
        }
        perform(action, proxy: proxy, bottomAnchorId: bottomAnchorId)
    }

    func beginFollowingBottom(
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        guard engine.hasAppeared else { return }
        jumpGeneration &+= 1
        let action = engine.beginFollowingBottom()
        activeReplyRowIds = []
        syncScrollAway(scrollAway)
        restartFollowWindow(scrollAway: scrollAway)

        guard !scheduledBottomScroll else { return }
        scheduledBottomScroll = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledBottomScroll = false
            guard case .followingBottom = self.engine.mode else { return }
            self.perform(action, proxy: proxy, bottomAnchorId: bottomAnchorId)
        }
    }

    func handleArrivedReply(
        _ replyId: String,
        rowIds: [String],
        rowLocationProvider: @escaping (String) -> TranscriptTableRowLocation?,
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        guard engine.beginArrivedReply(replyId), !rowIds.isEmpty else { return }
        jumpGeneration &+= 1
        activeReplyRowIds = rowIds
        self.rowLocationProvider = rowLocationProvider
        restartFollowWindow(scrollAway: scrollAway)
        scheduleReplyResolve(
            realignIfSameTarget: false,
            scrollAway: scrollAway,
            proxy: proxy,
            bottomAnchorId: bottomAnchorId
        )
    }

    /// 显式跳转定位到指定行：取消底部/回复自动跟随，使用统一平滑滚动器定位（未实例化时先通过 proxy 定位再避开顶栏微调）
    func jumpToRow(
        initialRowId: String,
        didExpandHistory: Bool,
        resolveRowId: @escaping () -> String?,
        rowLocationProvider: @escaping (String) -> TranscriptTableRowLocation?,
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        onLanded: @escaping () -> Void
    ) {
        expireTask?.cancel()
        expireTask = nil
        activeReplyRowIds = []
        self.rowLocationProvider = rowLocationProvider
        jumpGeneration &+= 1
        let generation = jumpGeneration

        let action = engine.beginJumpToRow(initialRowId)
        syncScrollAway(scrollAway)
        guard case .toRowCenter(let rowId, let animated) = action else { return }

        if didExpandHistory {
            smoothScroller.cancelActiveAnimation()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.jumpGeneration == generation else { return }
                let resolvedId = resolveRowId() ?? rowId
                self.executeJumpScroll(
                    rowId: resolvedId,
                    animated: animated,
                    generation: generation,
                    resolveRowId: resolveRowId,
                    proxy: proxy,
                    onLanded: onLanded
                )
            }
        } else {
            executeJumpScroll(
                rowId: rowId,
                animated: animated,
                generation: generation,
                resolveRowId: resolveRowId,
                proxy: proxy,
                onLanded: onLanded
            )
        }
    }

    private func executeJumpScroll(
        rowId: String,
        animated: Bool,
        generation: UInt64,
        resolveRowId: @escaping () -> String?,
        proxy: ScrollViewProxy,
        onLanded: @escaping () -> Void
    ) {
        if let location = rowLocationProvider?(rowId),
           smoothScroller.scrollToRowCenter(location: location, animated: animated) {
            onLanded()
            return
        }

        // 目标行尚未在 NSTableView 实例化或总行数未同步：先由 proxy.scrollTo 触发实例化并靠近视口中心，再在下一帧微调对齐
        smoothScroller.cancelActiveAnimation()
        proxy.scrollTo(rowId, anchor: .center)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.jumpGeneration == generation else { return }
            let currentRowId = resolveRowId() ?? rowId
            if let location = self.rowLocationProvider?(currentRowId) {
                _ = self.smoothScroller.scrollToRowCenter(
                    location: location,
                    animated: animated
                )
            }
            onLanded()
        }
    }

    private func scheduleReplyResolve(
        realignIfSameTarget: Bool,
        scrollAway: ScrollAwayState,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        pendingRealignIfSameTarget = pendingRealignIfSameTarget || realignIfSameTarget
        guard !scheduledReplyResolve else { return }
        scheduledReplyResolve = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledReplyResolve = false
            let realign = self.pendingRealignIfSameTarget
            self.pendingRealignIfSameTarget = false
            guard case .followingReply(let activeId, _) = self.engine.mode else { return }
            let heights = self.activeReplyRowIds.map { self.rowHeights[$0] }
            let action = self.engine.resolveReplyScroll(
                replyId: activeId,
                rowHeights: heights,
                realignIfSameTarget: realign
            )
            if action != .none {
                self.restartFollowWindow(scrollAway: scrollAway)
            }
            self.perform(action, proxy: proxy, bottomAnchorId: bottomAnchorId)
        }
    }

    private func restartFollowWindow(scrollAway: ScrollAwayState) {
        expireTask?.cancel()
        expireTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.followWindow)
            guard !Task.isCancelled, let self else { return }
            self.engine.endFollowWindow()
            self.activeReplyRowIds = []
            self.syncScrollAway(scrollAway)
        }
    }

    private func syncScrollAway(_ scrollAway: ScrollAwayState) {
        if scrollAway.isAway != engine.isAwayFromBottom {
            scrollAway.isAway = engine.isAwayFromBottom
        }
    }

    private func perform(
        _ action: TranscriptScrollAction,
        proxy: ScrollViewProxy,
        bottomAnchorId: String
    ) {
        switch action {
        case .none:
            return
        case .toBottom(let animated):
            if smoothScroller.scrollToBottom(animated: animated) {
                return
            }
            proxy.scrollTo(bottomAnchorId, anchor: .bottom)
        case .toReplyTop(_, let animated):
            guard let firstRowId = activeReplyRowIds.first else { return }
            if let location = rowLocationProvider?(firstRowId),
               smoothScroller.scrollToRowTop(location: location, animated: animated) {
                return
            }
            proxy.scrollTo(firstRowId, anchor: .top)
        case .toRowCenter(let rowId, let animated):
            if let location = rowLocationProvider?(rowId),
               smoothScroller.scrollToRowCenter(location: location, animated: animated) {
                return
            }
            proxy.scrollTo(rowId, anchor: .center)
        }
    }
}

/// 隔离层：只订阅当前 bot 自己的 `BotConversationModel`，后台其他 Bot 刷步数或完成回复零触发本视图重算
private struct ChatTranscriptBody: View {
    let state: AppState
    let target: ChatTarget
    @Bindable var model: BotConversationModel

    /// 空对话页头像直径
    private static let emptyAvatarSize: CGFloat = 56
    /// 空对话页斑点装饰区域相对头像的倍数
    private static let spotsScale: CGFloat = 3
    /// 底部锚点行 ID
    private static let bottomAnchorId = "chat-transcript-bottom"

    @State private var scrollAway = ScrollAwayState()
    @State private var hoverTracker = ReplyHoverTracker()
    @State private var highlightTracker = JumpHighlightTracker()
    @State private var scrollController = TranscriptScrollController()
    /// 已展开「过程」折叠的回复 ID
    @State private var expandedProcessReplyIds: Set<String> = []
    /// 已展开的长用户消息行 ID
    @State private var expandedUserMessageRowIds: Set<String> = []
    @Environment(\.conversationActivityGate) private var activityGate

    private var hasPendingBlockingSurfaces: Bool {
        guard let bot = target.bot else { return false }
        return !state.pendingBlockingSurfaces(for: bot).isEmpty
    }

    var body: some View {
        if model.displayRows.isEmpty && model.hiddenCount == 0 && model.pendingStartDate == nil && !hasPendingBlockingSurfaces {
            ActiveVisibilityContainer(activityGate: activityGate) {
                emptyState
            }
        } else {
            ScrollViewReader { proxy in
                List {
                    if model.hiddenCount > 0 {
                        rowContainer(topPadding: DS.Spacing.md) {
                            LoadEarlierButton(hiddenCount: model.hiddenCount) { model.loadMore() }
                        }
                        .id("__load_more__")
                    }

                    ForEach(model.displayRows) { row in
                        let isFirst = model.hiddenCount == 0 && row.id == model.displayRows.first?.id
                        let senderBot: Bot? = {
                            switch row.kind {
                            case .botPill(let senderId, _, _), .groupReply(_, let senderId, _, _, _, _, _):
                                return state.bots.first { $0.id == senderId }
                            case .notice(let task) where task.isGroupMemberTask:
                                return state.bots.first { $0.id == task.botId }
                            default:
                                return nil
                            }
                        }()
                        let isProcessExpanded: Bool = {
                            if case .replyHeader(let replyId, _, _, _, _, _) = row.kind {
                                return expandedProcessReplyIds.contains(replyId)
                            }
                            return false
                        }()
                        let isUserMessageExpanded: Bool = {
                            if case .userMessage = row.kind {
                                return expandedUserMessageRowIds.contains(row.id)
                            }
                            return false
                        }()

                        let surfaceForRow: BotSurface? = {
                            if case .a2uiSurface(let surfaceId) = row.kind {
                                return state.surface(id: surfaceId)
                            }
                            return nil
                        }()

                        rowContainer(topPadding: isFirst ? DS.Spacing.md : 0) {
                            FlatTranscriptRowView(
                                row: row,
                                senderBot: senderBot,
                                surface: surfaceForRow,
                                mentionNames: { if case .groupReply = row.kind { return state.bots.map(\.name) } else { return [] } }(),
                                language: L10n.resolved,
                                chatFontSize: state.featureSettings.chatFontSize,
                                isProcessExpanded: isProcessExpanded,
                                isUserMessageExpanded: isUserMessageExpanded,
                                hoverTracker: hoverTracker,
                                highlightTracker: highlightTracker,
                                onToggleProcess: { replyId in
                                    withAnimation(DS.Motion.quick) {
                                        if expandedProcessReplyIds.contains(replyId) {
                                            expandedProcessReplyIds.remove(replyId)
                                        } else {
                                            expandedProcessReplyIds.insert(replyId)
                                        }
                                    }
                                },
                                onToggleUserMessageExpanded: { rowId in
                                    withAnimation(DS.Motion.quick) {
                                        if expandedUserMessageRowIds.contains(rowId) {
                                            expandedUserMessageRowIds.remove(rowId)
                                        } else {
                                            expandedUserMessageRowIds.insert(rowId)
                                        }
                                    }
                                },
                                onRetryTask: { state.retryTask($0) },
                                onQuoteMessage: { taskId, source, followUpId, text in
                                    state.quoteMessage(
                                        taskId: taskId,
                                        source: source,
                                        followUpId: followUpId,
                                        text: text,
                                        for: target.id
                                    )
                                },
                                onJumpToTarget: { target in
                                    jumpToTarget(target, proxy: proxy)
                                },
                                onMissingFile: { title in
                                    state.statusBanner = L("「\(title)」原文件已移动或删除", "\"\(title)\" was moved or deleted")
                                },
                                onSurfaceAction: { surface, actionName, context, data in
                                    state.submitSurfaceAction(surface, actionName: actionName, context: context, data: data)
                                }
                            )
                            .equatable()
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                                scrollController.updateRowHeight(
                                    height,
                                    for: row.id,
                                    replyId: row.scrollReplyId,
                                    scrollAway: scrollAway,
                                    proxy: proxy,
                                    bottomAnchorId: Self.bottomAnchorId
                                )
                            }
                        }
                        .id(row.id)
                    }

                    // 唯一思考态 / 子 Agent 面板始终位于时间线末尾；群聊为每位正在回应的成员显示「正在输入」气泡
                    if case .group(let group) = target {
                        let busy = state.busyMembers(of: group)
                        if !busy.isEmpty {
                            rowContainer {
                                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                                    ForEach(busy, id: \.bot.id) { GroupTypingRow(bot: $0.bot) }
                                }
                                .padding(.bottom, DS.Spacing.section)
                            }
                            .id("__thinking__")
                        }
                    } else if let bot = target.bot, let pendingStartDate = model.pendingStartDate {
                        rowContainer {
                            AssistantThinkingView(
                                state: state,
                                bot: bot,
                                startedAt: pendingStartDate
                            )
                            .padding(.bottom, DS.Spacing.section)
                        }
                        .id("__thinking__")
                    } else if let bot = target.bot, !state.subagents(for: bot).isEmpty {
                        rowContainer {
                            SubagentPanel(state: state, bot: bot)
                                .padding(.bottom, DS.Spacing.section)
                        }
                        .id("__subagents__")
                    }

                    Color.clear
                        .frame(height: 1)
                        .background {
                            TranscriptScrollViewFinder { scrollController.attachScrollView($0) }
                        }
                        .id(Self.bottomAnchorId)
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.defaultMinListRowHeight, 1)
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    scrollController.updateContainerHeight(height)
                }
                .onScrollGeometryChange(for: ScrollGeometrySnapshot.self) { geometry in
                    ScrollGeometrySnapshot(
                        contentHeight: geometry.contentSize.height,
                        visibleMinY: geometry.visibleRect.minY,
                        visibleMaxY: geometry.visibleRect.maxY,
                        visibleHeight: geometry.visibleRect.height,
                        scrollViewportHeight: geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
                    )
                } action: { _, snapshot in
                    scrollController.handleScrollGeometry(
                        snapshot,
                        scrollAway: scrollAway,
                        proxy: proxy,
                        bottomAnchorId: Self.bottomAnchorId
                    )
                }
                .onAppear {
                    scrollController.handleAppear(proxy: proxy, bottomAnchorId: Self.bottomAnchorId)
                }
                .background {
                    ScrollViewVisibilityBinder(activityGate: activityGate, controller: scrollController)
                    ConversationReadTracker(
                        state: state,
                        conversationId: target.id,
                        scrollAway: scrollAway,
                        activityGate: activityGate
                    )
                }
                .onReceive(NotificationCenter.default.publisher(for: .debugLoadAllTurns)) { _ in
                    model.loadAll()
                }
                .onChange(of: model.latestUserKey) { oldKey, newKey in
                    guard newKey != nil, oldKey != newKey else { return }
                    scrollController.beginFollowingBottom(
                        scrollAway: scrollAway,
                        proxy: proxy,
                        bottomAnchorId: Self.bottomAnchorId
                    )
                }
                .onChange(of: model.pendingCount) { oldCount, newCount in
                    // 仅在点击「重试」或新任务进入 pending 时滚底；收到回复由 arrivedReplyId 按高度智能滚动
                    guard newCount > oldCount else { return }
                    scrollController.beginFollowingBottom(
                        scrollAway: scrollAway,
                        proxy: proxy,
                        bottomAnchorId: Self.bottomAnchorId
                    )
                }
                .onChange(of: model.arrivedReplyId) { _, replyId in
                    guard let replyId else { return }
                    let rowIds = model.displayRows.filter { $0.scrollReplyId == replyId }.map(\.id)
                    scrollController.handleArrivedReply(
                        replyId,
                        rowIds: rowIds,
                        rowLocationProvider: { targetRowId in
                            tableRowLocation(for: targetRowId)
                        },
                        scrollAway: scrollAway,
                        proxy: proxy,
                        bottomAnchorId: Self.bottomAnchorId
                    )
                }
                .overlay(alignment: .bottom) {
                    JumpToBottomOverlay(
                        state: state,
                        conversationId: target.id,
                        scrollAway: scrollAway,
                        activityGate: activityGate
                    ) {
                        scrollController.beginFollowingBottom(
                            scrollAway: scrollAway,
                            proxy: proxy,
                            bottomAnchorId: Self.bottomAnchorId
                        )
                        if state.unreadCount(for: target.id) > 0 {
                            state.markRead(conversationId: target.id)
                        }
                    }
                }
            }
        }
    }

    /// 显式跳转定位到指定原消息（必要时自动展开更早历史）
    private func jumpToTarget(_ target: TranscriptJumpTarget, proxy: ScrollViewProxy) {
        guard let resolution = model.revealAndResolveRowId(for: target) else { return }
        scrollController.jumpToRow(
            initialRowId: resolution.rowId,
            didExpandHistory: resolution.didExpandHistory,
            resolveRowId: { model.resolveRowId(for: target) },
            rowLocationProvider: { tableRowLocation(for: $0) },
            scrollAway: scrollAway,
            proxy: proxy,
            onLanded: {
                highlightTracker.flash(target)
            }
        )
    }

    /// 计算指定 displayRow 在底层 NSTableView 中的精确行号与预期总行数
    private func tableRowLocation(for rowId: String) -> TranscriptTableRowLocation? {
        let loadMoreOffset = model.hiddenCount > 0 ? 1 : 0
        guard let displayIndex = model.displayRows.firstIndex(where: { $0.id == rowId }) else {
            return nil
        }
        let trailingStatusCount: Int = {
            switch target {
            case .bot(let bot): return (model.pendingStartDate != nil || !state.pendingBlockingSurfaces(for: bot).isEmpty || !state.subagents(for: bot).isEmpty) ? 1 : 0
            case .group(let group): return state.busyMembers(of: group).isEmpty ? 0 : 1
            }
        }()
        return TranscriptTableRowLocation(
            rowIndex: loadMoreOffset + displayIndex,
            expectedTotalRows: loadMoreOffset + model.displayRows.count + trailingStatusCount + 1
        )
    }

    private func rowContainer<Content: View>(
        topPadding: CGFloat = 0,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .frame(maxWidth: ChatTranscriptView.readableWidth, alignment: .leading)
            .padding(.horizontal, WindowLayout.transcriptHorizontalPadding)
            .padding(.top, topPadding)
            .frame(maxWidth: .infinity, alignment: .center)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            VStack(spacing: DS.Spacing.lg) {
                Group {
                    switch target {
                    case .bot(let bot): BotAvatar(bot: bot, size: Self.emptyAvatarSize)
                    case .group: GroupAvatar(members: state.members(of: target), size: Self.emptyAvatarSize)
                    }
                }
                .background { FawnSpots().frame(width: Self.emptyAvatarSize * Self.spotsScale, height: Self.emptyAvatarSize * Self.spotsScale) }
                Text(target.name)
                    .font(.title2.weight(.semibold))
            }
        } description: {
            switch target {
            case .bot(let bot):
                Text(bot.summary ?? L("输入消息开始对话，按 @ 可调用工具与上下文", "Type a message to start chatting. Press @ for tools and context."))
            case .group:
                Text(L("发消息所有成员都会回应，@ 某个 Bot 就只有它回应；@ 群外的 Bot 会拉它进群", "Everyone responds to your message; @ a Bot to ask only that Bot. @ a Bot outside the group to invite it."))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 仅观察 `activityGate.isActive` 的零尺寸叶子：同步底层 `NSScrollView.isHidden`，不触发外层 `ChatTranscriptBody` 与 `List` 重算
private struct ScrollViewVisibilityBinder: View {
    var activityGate: ConversationActivityGate?
    let controller: TranscriptScrollController

    var body: some View {
        let isActive = activityGate?.isActive ?? true
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear { controller.setScrollViewActive(isActive) }
            .onChange(of: isActive) { _, active in
                controller.setScrollViewActive(active)
            }
    }
}

/// 仅观察 `activityGate.isActive` 的空状态显隐容器，避免非空对话流订阅可见性变化
private struct ActiveVisibilityContainer<Content: View>: View {
    var activityGate: ConversationActivityGate?
    @ViewBuilder let content: () -> Content

    var body: some View {
        if activityGate?.isActive ?? true {
            content()
        } else {
            Color.clear
        }
    }
}

/// 独立零尺寸已读协调叶子：隔离订阅聚焦态、滚离底部与当前会话未读数，零触发外层 `List` 重算。
/// - 严格满足「前台聚焦 && 在底部 (!isAway) && 有未读」才自动标已读，翻看历史时绝不误消。
private struct ConversationReadTracker: View {
    let state: AppState
    let conversationId: String
    let scrollAway: ScrollAwayState
    var activityGate: ConversationActivityGate?

    var body: some View {
        let isGateActive = activityGate?.isActive ?? true
        let isFocused = isGateActive && state.focusedConversationId == conversationId
        let isAway = scrollAway.isAway
        let unreadCount = state.unreadCount(for: conversationId)

        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                markReadIfEligible(isFocused: isFocused, isAway: isAway, unreadCount: unreadCount)
            }
            .onChange(of: isFocused) { _, focused in
                markReadIfEligible(isFocused: focused, isAway: isAway, unreadCount: unreadCount)
            }
            .onChange(of: isAway) { _, away in
                markReadIfEligible(isFocused: isFocused, isAway: away, unreadCount: unreadCount)
            }
            .onChange(of: unreadCount) { _, count in
                markReadIfEligible(isFocused: isFocused, isAway: isAway, unreadCount: count)
            }
    }

    private func markReadIfEligible(isFocused: Bool, isAway: Bool, unreadCount: Int) {
        if isFocused && !isAway && unreadCount > 0 {
            state.markRead(conversationId: conversationId)
        }
    }
}

/// 独立的「回到底部」浮层按钮：只订阅 ScrollAwayState、可见性闸门与当前会话未读数，显隐动画绝不触发 List 重算
private struct JumpToBottomOverlay: View {
    let state: AppState
    let conversationId: String
    var scrollAway: ScrollAwayState
    var activityGate: ConversationActivityGate?
    let onTap: () -> Void

    var body: some View {
        let visible = scrollAway.isAway && (activityGate?.isActive ?? true)
        let unreadCount = visible ? state.unreadCount(for: conversationId) : 0
        TranscriptJumpToBottomButton(isVisible: visible, unreadCount: unreadCount, onTap: onTap)
    }
}

// MARK: - 扁平单行渲染（完全脱离 AppState，顶层 Equatable 隔离）

private struct FlatTranscriptRowView: View, Equatable {
    let row: TranscriptDisplayRow
    let senderBot: Bot?
    /// 内联 A2UI 卡片数据（仅 `.a2uiSurface` 行有）
    let surface: BotSurface?
    /// 群发言里要高亮的 @ 名字（仅群聊发言行有）
    let mentionNames: [String]
    let language: ResolvedLanguage
    let chatFontSize: ChatFontSize
    let isProcessExpanded: Bool
    let isUserMessageExpanded: Bool
    let hoverTracker: ReplyHoverTracker
    let highlightTracker: JumpHighlightTracker
    let onToggleProcess: (String) -> Void
    let onToggleUserMessageExpanded: (String) -> Void
    let onRetryTask: (DispatchTask) -> Void
    let onQuoteMessage: (String, QuotedMessage.Source, String?, String) -> Void
    let onJumpToTarget: (TranscriptJumpTarget) -> Void
    let onMissingFile: (String) -> Void
    let onSurfaceAction: (BotSurface, String, [String: A2UIValue]?, [String: A2UIValue]?) -> Void

    nonisolated static func == (lhs: FlatTranscriptRowView, rhs: FlatTranscriptRowView) -> Bool {
        lhs.row == rhs.row
            && lhs.senderBot == rhs.senderBot
            && lhs.surface == rhs.surface
            && lhs.mentionNames == rhs.mentionNames
            && lhs.language == rhs.language
            && lhs.chatFontSize == rhs.chatFontSize
            && lhs.isProcessExpanded == rhs.isProcessExpanded
            && lhs.isUserMessageExpanded == rhs.isUserMessageExpanded
    }

    private var pulseStyle: TranscriptJumpPulseModifier.Style {
        if case .userMessage = row.kind {
            return .userBubble
        }
        return .leadingMessage
    }

    var body: some View {
        // 属于某条回复的扁平行携带统一 replyId，把悬停热区覆盖到含 bottomPadding 的整行，跨块移动零缝隙
        if let replyId = row.kind.replyId {
            rowBody
                .modifier(
                    TranscriptJumpPulseModifier(
                        rowId: row.id,
                        replyId: replyId,
                        style: pulseStyle,
                        tracker: highlightTracker
                    )
                )
                .transcriptRowSpacing(row)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onHover { hoverTracker.setHovering($0, rowId: row.id, replyId: replyId) }
        } else {
            rowBody
                .modifier(
                    TranscriptJumpPulseModifier(
                        rowId: row.id,
                        replyId: nil,
                        style: pulseStyle,
                        tracker: highlightTracker
                    )
                )
                .transcriptRowSpacing(row)
        }
    }

    private var rowBody: some View {
        TranscriptRowBody(
            row: row,
            senderBot: senderBot,
            chatFontSize: chatFontSize,
            isProcessExpanded: isProcessExpanded,
            onToggleProcess: onToggleProcess,
            onRetryTask: onRetryTask,
            onJumpToTarget: onJumpToTarget
        ) {
            macRow
        }
    }

    /// 依赖 Mac 能力的行：带内联胶囊的用户消息、群聊发言、附件（Quick Look）、交互卡片与悬停操作栏
    @ViewBuilder
    private var macRow: some View {
        switch row.kind {
        case .userMessage(let taskId, let followUpId, let prompt, let segments, let date, let imSource, let reachableFilePaths, let attributedTexts):
            UserMessageView(
                prompt: prompt,
                segments: segments,
                date: date,
                imSource: imSource,
                language: language,
                chatFontSize: chatFontSize,
                reachableFilePaths: reachableFilePaths,
                attributedTexts: attributedTexts,
                isExpanded: isUserMessageExpanded,
                onToggleExpanded: { onToggleUserMessageExpanded(row.id) },
                onJumpToQuote: onJumpToTarget,
                onQuote: { text in
                    onQuoteMessage(taskId, .user, followUpId, text)
                }
            )
            .equatable()

        case .groupReply(_, _, let blocks, let fallbackText, let attachments, let imagePixelSizes, let fileSubtitles):
            if let senderBot {
                GroupReplyBubble(bot: senderBot) {
                    GroupReplyContent(blocks: blocks, fallbackText: fallbackText, mentionNames: mentionNames, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize) {
                        if !attachments.isEmpty {
                            MediaAttachmentGallery(items: attachments, alignment: .leading, imagePixelSizes: imagePixelSizes, fileSubtitles: fileSubtitles)
                                .equatable()
                        }
                    }
                }
                .textSelection(.enabled)
            }

        case .replyAttachments(_, let items, let imagePixelSizes, let fileSubtitles):
            MediaAttachmentGallery(
                items: items,
                alignment: .leading,
                imagePixelSizes: imagePixelSizes,
                fileSubtitles: fileSubtitles
            )
            .equatable()

        case .replyActions(let replyId, let taskId, let text, let date, let isIndented):
            HoverReplyActionBar(
                replyId: replyId,
                text: text,
                date: date,
                isIndented: isIndented,
                hoverTracker: hoverTracker,
                onQuote: { onQuoteMessage(taskId, .reply, nil, text) }
            )

        case .a2uiSurface:
            if let surface {
                InlineA2UISurfaceCard(surface: surface) { actionName, context, data in
                    onSurfaceAction(surface, actionName, context, data)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

        default:
            EmptyView()
        }
    }
}

/// 跳转脉冲关键帧状态
private struct JumpPulseKeyframes {
    /// 缩放比例（仅右对齐用户气泡使用）
    var scale: CGFloat = 1
    /// 水平轻推偏移（仅左对齐助手回复使用）
    var offsetX: CGFloat = 0
    /// 呼吸不透明度（左对齐助手回复与减弱动态效果模式使用）
    var opacity: Double = 1
    /// 轻柔提亮幅度（仅右对齐用户气泡使用）
    var brightness: Double = 0
    /// 品牌色光晕不透明度（仅右对齐用户气泡使用）
    var glowOpacity: Double = 0
}

/// 跳转定位后的消息本体双拍轻弹脉冲（独立观察 JumpHighlightTracker，不破坏外层 Equatable 隔离）
private struct TranscriptJumpPulseModifier: ViewModifier {
    /// 脉冲样式：区分右对齐用户气泡与左对齐助手回复
    enum Style {
        case userBubble
        case leadingMessage
    }

    /// 第一拍上扬时长（秒）
    private static let firstBeatRiseDuration: TimeInterval = 0.14
    /// 第一拍回落时长（秒）
    private static let firstBeatSettleDuration: TimeInterval = 0.20
    /// 第二拍上扬时长（秒）
    private static let secondBeatRiseDuration: TimeInterval = 0.12
    /// 第二拍回落时长（秒）
    private static let secondBeatSettleDuration: TimeInterval = 0.26

    /// 用户气泡第一拍放大比例
    private static let userFirstScale: CGFloat = 1.03
    /// 用户气泡第一拍轻微回弹比例
    private static let userSettleScale: CGFloat = 0.996
    /// 用户气泡第二拍放大比例
    private static let userSecondScale: CGFloat = 1.016
    /// 用户气泡第一拍提亮幅度
    private static let userFirstBrightness: Double = 0.15
    /// 用户气泡两拍间保持的轻提亮幅度
    private static let userMidBrightness: Double = 0.04
    /// 用户气泡第二拍提亮幅度
    private static let userSecondBrightness: Double = 0.10
    /// 用户气泡第一拍光晕不透明度
    private static let userFirstGlowOpacity: Double = 0.32
    /// 用户气泡两拍间光晕不透明度
    private static let userMidGlowOpacity: Double = 0.10
    /// 用户气泡第二拍光晕不透明度
    private static let userSecondGlowOpacity: Double = 0.20
    /// 用户气泡光晕模糊半径
    private static let userGlowRadius: CGFloat = 8

    /// 左对齐消息第一拍水平轻推距离
    private static let leadingFirstOffsetX: CGFloat = 4
    /// 左对齐消息第二拍水平轻推距离
    private static let leadingSecondOffsetX: CGFloat = 2
    /// 左对齐消息第一拍呼吸不透明度
    private static let leadingFirstOpacity: Double = 0.55
    /// 左对齐消息第二拍呼吸不透明度
    private static let leadingSecondOpacity: Double = 0.78

    /// 减弱动态效果模式下的第一拍不透明度
    private static let reduceMotionFirstOpacity: Double = 0.60
    /// 减弱动态效果模式下的第二拍不透明度
    private static let reduceMotionSecondOpacity: Double = 0.80

    let rowId: String
    let replyId: String?
    let style: Style
    var tracker: JumpHighlightTracker

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 仅当本行命中跳转目标时递增，驱动单次关键帧动画（自动清除高亮时不变，避免二次触发）
    @State private var pulseTrigger: UInt64 = 0
    /// 是否正在播放脉冲动画：常态为 false，避免对数百条普通列表行常驻 5 轨 keyframeAnimator 与 shadow/brightness 图层
    @State private var isAnimatingPulse = false
    /// 脉冲总时长 + 余量（秒），结束后卸载关键帧动画容器回归零开销常态
    private static let pulseCleanupDelay: Duration = .milliseconds(800)

    func body(content: Content) -> some View {
        Group {
            if isAnimatingPulse {
                let glowRadius = Self.userGlowRadius
                content
                    .keyframeAnimator(initialValue: JumpPulseKeyframes(), trigger: pulseTrigger) { view, value in
                        view
                            .scaleEffect(value.scale, anchor: .trailing)
                            .offset(x: value.offsetX)
                            .opacity(value.opacity)
                            .brightness(value.brightness)
                            .shadow(
                                color: value.glowOpacity > 0 ? BrandTheme.accent.opacity(value.glowOpacity) : .clear,
                                radius: value.glowOpacity > 0 ? glowRadius : 0
                            )
                    } keyframes: { _ in
                        let isUserBubble = !reduceMotion && style == .userBubble
                        let isLeadingMessage = !reduceMotion && style == .leadingMessage
                        let firstOpacity = reduceMotion
                            ? Self.reduceMotionFirstOpacity
                            : (isLeadingMessage ? Self.leadingFirstOpacity : 1)
                        let secondOpacity = reduceMotion
                            ? Self.reduceMotionSecondOpacity
                            : (isLeadingMessage ? Self.leadingSecondOpacity : 1)

                        KeyframeTrack(\.scale) {
                            CubicKeyframe(isUserBubble ? Self.userFirstScale : 1, duration: Self.firstBeatRiseDuration)
                            SpringKeyframe(isUserBubble ? Self.userSettleScale : 1, duration: Self.firstBeatSettleDuration, spring: .snappy)
                            CubicKeyframe(isUserBubble ? Self.userSecondScale : 1, duration: Self.secondBeatRiseDuration)
                            SpringKeyframe(1, duration: Self.secondBeatSettleDuration, spring: .snappy)
                        }
                        KeyframeTrack(\.offsetX) {
                            CubicKeyframe(isLeadingMessage ? Self.leadingFirstOffsetX : 0, duration: Self.firstBeatRiseDuration)
                            SpringKeyframe(0, duration: Self.firstBeatSettleDuration, spring: .snappy)
                            CubicKeyframe(isLeadingMessage ? Self.leadingSecondOffsetX : 0, duration: Self.secondBeatRiseDuration)
                            SpringKeyframe(0, duration: Self.secondBeatSettleDuration, spring: .snappy)
                        }
                        KeyframeTrack(\.opacity) {
                            CubicKeyframe(firstOpacity, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(1, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(secondOpacity, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(1, duration: Self.secondBeatSettleDuration)
                        }
                        KeyframeTrack(\.brightness) {
                            CubicKeyframe(isUserBubble ? Self.userFirstBrightness : 0, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(isUserBubble ? Self.userMidBrightness : 0, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(isUserBubble ? Self.userSecondBrightness : 0, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(0, duration: Self.secondBeatSettleDuration)
                        }
                        KeyframeTrack(\.glowOpacity) {
                            CubicKeyframe(isUserBubble ? Self.userFirstGlowOpacity : 0, duration: Self.firstBeatRiseDuration)
                            CubicKeyframe(isUserBubble ? Self.userMidGlowOpacity : 0, duration: Self.firstBeatSettleDuration)
                            CubicKeyframe(isUserBubble ? Self.userSecondGlowOpacity : 0, duration: Self.secondBeatRiseDuration)
                            CubicKeyframe(0, duration: Self.secondBeatSettleDuration)
                        }
                    }
            } else {
                content
            }
        }
        .onChange(of: tracker.pulseRevision, initial: true) { _, revision in
            guard revision > 0,
                  pulseTrigger != revision,
                  tracker.highlightedTarget?.matches(rowId: rowId, replyId: replyId) == true else {
                return
            }
            isAnimatingPulse = true
            pulseTrigger = revision
        }
        .task(id: pulseTrigger) {
            guard isAnimatingPulse else { return }
            try? await Task.sleep(for: Self.pulseCleanupDelay)
            guard !Task.isCancelled else { return }
            isAnimatingPulse = false
        }
    }
}

extension ContextAttachment.Kind {
    var symbol: String {
        MediaFileClassifier.symbol(for: self)
    }
}
