import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 原生 UICollectionView 对话流列表控制器：
/// - 用 `UIHostingConfiguration` 100% 复用 `LuluBotDesign` 行渲染与 `Equatable` 隔离
/// - 尾部思考态 / 子代理 / 群聊输入作为 diffable snapshot 的条件 item，空闲时不占位
/// - 滚动完全交给 `ChatTranscriptScrollDriver`（直连共享 `TranscriptScrollEngine`）
@MainActor
final class ChatTranscriptCollectionController: UIViewController {
    private enum Section: Hashable, Sendable {
        case main
    }

    private enum ListItem: Hashable, Sendable {
        case loadEarlier
        case row(String)
        case tailThinking
        case tailSubagents
        case tailGroupTyping
    }

    /// 单个展示行的渲染快照（仅载荷变化时 reconfigure 对应 cell）
    private struct RowSnapshot: Equatable {
        let row: TranscriptDisplayRow
        let isFirst: Bool
        let senderBot: Bot?
        let surface: BotSurface?
        let mentionNames: [String]
        let isProcessExpanded: Bool
        let isUserMessageExpanded: Bool
        let dynamicTypeSize: DynamicTypeSize
    }

    /// 对话正文字号档位
    static let chatFontSize = ChatFontSize.mobile

    let session: EngineSession
    let conversationId: String
    let model: BotConversationModel
    var onQuoteFocused: (() -> Void)?
    var onOpenArtifact: ((ArtifactReference) -> Void)?

    private(set) var collectionView: UICollectionView!
    private var dataSource: UICollectionViewDiffableDataSource<Section, ListItem>!
    private lazy var scrollDriver = ChatTranscriptScrollDriver { [weak self] rowId in
        self?.dataSource.indexPath(for: .row(rowId))
    }
    private lazy var swipeQuoteController = ChatReplySwipeQuoteController(
        resolveQuoteId: { [weak self] indexPath in
            self?.quotableId(at: indexPath)
        },
        onTriggerQuote: { [weak self] quoteId in
            self?.quoteMessage(quoteId: quoteId)
        }
    )

    var scrollAwayState: ChatScrollAwayState { scrollDriver.scrollAwayState }

    private var dynamicTypeSize: DynamicTypeSize
    private var expandedProcessReplyIds: Set<String> = []
    private var expandedUserMessageRowIds: Set<String> = []
    private var rowSnapshots: [String: RowSnapshot] = [:]
    private var lastLoadEarlierCount: Int = 0
    private var lastTailThinkingStart: Date?
    private var lastSubagentSignature: [SubagentTerminalInfo] = []
    private var lastTailShowsRex: Bool = false
    private var lastGroupBusyIds: [String] = []
    private var lastUserKey: String?
    private var lastPendingCount: Int = 0
    private var lastArrivedReplyId: String?
    private var isObserving = false
    private var hasScheduledSync = false

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    init(
        session: EngineSession,
        conversationId: String,
        model: BotConversationModel,
        dynamicTypeSize: DynamicTypeSize
    ) {
        self.session = session
        self.conversationId = conversationId
        self.model = model
        self.dynamicTypeSize = dynamicTypeSize
        self.lastUserKey = model.latestUserKey
        self.lastPendingCount = model.pendingCount
        self.lastArrivedReplyId = model.arrivedReplyId
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        setupCollectionView()
        setupDataSource()
        applyDataAndScrollTriggers(isInitialLoad: true)
        startObserving()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scrollDriver.handleDidAppear()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        swipeQuoteController.cancelActiveSwipe()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollDriver.handleLayoutSubviews()
    }

    func markPrewarming(_ prewarming: Bool) {
        if !prewarming, isViewLoaded {
            scrollDriver.handlePrewarmFinished()
        }
    }

    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        guard isViewLoaded else { return }
        applyDataAndScrollTriggers(isInitialLoad: false, forceReconfigureAll: true)
    }

    func updateBottomOverlayHeight(_ overlayHeightFromBottom: CGFloat) {
        guard isViewLoaded else { return }
        scrollDriver.updateBottomOverlayHeight(overlayHeightFromBottom)
    }

    func scrollToBottomFromUserButton() {
        scrollDriver.scrollToBottom(interruptMomentum: true)
    }

    func jump(to target: TranscriptJumpTarget) {
        guard let resolution = model.revealAndResolveRowId(for: target) else { return }
        if resolution.didExpandHistory {
            applyDataAndScrollTriggers(isInitialLoad: false)
        }
        let resolvedId = model.resolveRowId(for: target) ?? resolution.rowId
        scrollDriver.jumpToRow(resolvedId)
    }

    // MARK: - UICollectionView 搭建

    private func setupCollectionView() {
        var listConfig = UICollectionLayoutListConfiguration(appearance: .plain)
        listConfig.showsSeparators = false
        listConfig.backgroundColor = .clear
        let layout = UICollectionViewCompositionalLayout.list(using: listConfig)

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        // 同「信息」App：顶部导航与底部悬浮输入栏下采用原生柔边虚化
        collectionView.topEdgeEffect.style = .soft
        collectionView.bottomEdgeEffect.style = .soft
        scrollDriver.onCellDidEndDisplaying = { [weak self] cell in
            self?.swipeQuoteController.resetCellIfNeeded(cell, quoteId: nil)
        }
        scrollDriver.attach(collectionView)
        swipeQuoteController.attach(to: collectionView)

        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func setupDataSource() {
        let cellRegistration = UICollectionView.CellRegistration<UICollectionViewListCell, ListItem> { [weak self] cell, _, item in
            self?.configure(cell: cell, for: item)
        }
        dataSource = UICollectionViewDiffableDataSource<Section, ListItem>(collectionView: collectionView) { collectionView, indexPath, item in
            collectionView.dequeueConfiguredReusableCell(using: cellRegistration, for: indexPath, item: item)
        }
    }

    private func configure(cell: UICollectionViewListCell, for item: ListItem) {
        let openURLAction = OpenURLAction { [weak self] url in
            if let artifact = ArtifactReference.parse(url) {
                self?.onOpenArtifact?(artifact)
                return .handled
            }
            guard url.isFileURL else { return .systemAction }
            Task { await RemoteMedia.previewRemote(url) }
            return .handled
        }

        switch item {
        case .loadEarlier:
            let hiddenCount = model.hiddenCount
            cell.contentConfiguration = UIHostingConfiguration {
                LoadEarlierButton(hiddenCount: hiddenCount) { [weak self] in
                    self?.model.loadMore()
                }
                .dynamicTypeSize(dynamicTypeSize)
            }
            .margins(.top, DS.Spacing.md)
            .margins(.leading, DS.Spacing.xxl)
            .margins(.trailing, DS.Spacing.xxl)
            .margins(.bottom, 0)
            .minSize(width: nil, height: 0)

        case .row(let rowId):
            guard let snap = rowSnapshots[rowId] else {
                cell.contentConfiguration = nil
                return
            }
            cell.contentConfiguration = UIHostingConfiguration {
                ChatRowCell(
                    row: snap.row,
                    senderBot: snap.senderBot,
                    surface: snap.surface,
                    mentionNames: snap.mentionNames,
                    chatFontSize: Self.chatFontSize,
                    isProcessExpanded: snap.isProcessExpanded,
                    isUserMessageExpanded: snap.isUserMessageExpanded,
                    onToggleProcess: { [weak self] replyId in self?.toggleProcess(replyId) },
                    onToggleUserMessageExpanded: { [weak self] id in self?.toggleUserMessageExpanded(id) },
                    onRetryTask: { [weak self] task in self?.session.perform(.retryTask(task)) },
                    onQuoteMessage: { [weak self] taskId, source, followUpId, text in
                        self?.quoteMessage(taskId: taskId, source: source, followUpId: followUpId, text: text)
                    },
                    onJumpToTarget: { [weak self] target in self?.jump(to: target) },
                    onSurfaceAction: { [weak self] surface, name, context, data in
                        self?.session.perform(.submitSurfaceAction(surface, actionName: name, context: context, data: data))
                    }
                )
                .dynamicTypeSize(snap.dynamicTypeSize)
                .environment(\.openURL, openURLAction)
            }
            .margins(.top, snap.isFirst ? DS.Spacing.md : 0)
            .margins(.leading, DS.Spacing.xxl)
            .margins(.trailing, DS.Spacing.xxl)
            .margins(.bottom, 0)
            .minSize(width: nil, height: 0)

        case .tailThinking:
            guard let bot = mirror.target(for: conversationId)?.bot,
                  let startedAt = model.pendingStartDate else {
                cell.contentConfiguration = nil
                return
            }
            let hasSubagents = !mirror.subagents(for: bot).isEmpty
            cell.contentConfiguration = UIHostingConfiguration {
                ChatThinkingTailView(mirror: mirror, bot: bot, startedAt: startedAt)
                    .padding(.bottom, hasSubagents ? DS.Spacing.md : DS.Spacing.section)
                    .dynamicTypeSize(dynamicTypeSize)
            }
            .margins(.top, 0)
            .margins(.leading, DS.Spacing.xxl)
            .margins(.trailing, DS.Spacing.xxl)
            .margins(.bottom, 0)
            .minSize(width: nil, height: 0)

        case .tailSubagents:
            guard let bot = mirror.target(for: conversationId)?.bot else {
                cell.contentConfiguration = nil
                return
            }
            let subagents = mirror.subagents(for: bot)
            let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
            cell.contentConfiguration = UIHostingConfiguration {
                SubagentActivityPanel(
                    subagents: subagents,
                    agent: { [mirror] in mirror.agent(for: $0) },
                    onStop: { [session] in session.perform(.stopSubagent(name: $0.name)) }
                ) { [session] subagent in
                    if showsRex {
                        Button {
                            session.openInRex(bot, subagentName: subagent.name)
                        } label: {
                            Image(systemName: SessionTerminalEntry.symbolName)
                                .font(.subheadline)
                                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverIconButton()
                        .accessibilityLabel(L("用 Rex 打开", "Open in Rex"))
                        .help(L("用 Rex 打开", "Open in Rex"))
                    }
                }
                .padding(.bottom, DS.Spacing.section)
                .dynamicTypeSize(dynamicTypeSize)
            }
            .margins(.top, 0)
            .margins(.leading, DS.Spacing.xxl)
            .margins(.trailing, DS.Spacing.xxl)
            .margins(.bottom, 0)
            .minSize(width: nil, height: 0)

        case .tailGroupTyping:
            guard let group = mirror.target(for: conversationId)?.group else {
                cell.contentConfiguration = nil
                return
            }
            let busy = mirror.busyMembers(of: group)
            cell.contentConfiguration = UIHostingConfiguration {
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    ForEach(busy, id: \.bot.id) { GroupTypingRow(bot: $0.bot) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, DS.Spacing.section)
                .dynamicTypeSize(dynamicTypeSize)
            }
            .margins(.top, 0)
            .margins(.leading, DS.Spacing.xxl)
            .margins(.trailing, DS.Spacing.xxl)
            .margins(.bottom, 0)
            .minSize(width: nil, height: 0)
        }

        var bg = UIBackgroundConfiguration.clear()
        bg.backgroundColor = .clear
        cell.backgroundConfiguration = bg

        let itemQuoteId: String? = if case .row(let rowId) = item { rowSnapshots[rowId]?.row.quoteGroupId } else { nil }
        swipeQuoteController.resetCellIfNeeded(cell, quoteId: itemQuoteId)
    }

    private func quotableId(at indexPath: IndexPath) -> String? {
        guard case .row(let rowId) = dataSource.itemIdentifier(for: indexPath),
              let snap = rowSnapshots[rowId],
              let quoteId = snap.row.quoteGroupId,
              let source = model.quoteSources[quoteId],
              !source.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return quoteId
    }

    private func quoteMessage(quoteId: String) {
        guard let source = model.quoteSources[quoteId] else { return }
        quoteMessage(taskId: source.taskId, source: source.source, followUpId: source.followUpId, text: source.text)
    }

    private func quoteMessage(
        taskId: String,
        source: QuotedMessage.Source,
        followUpId: String?,
        text: String
    ) {
        if drafts.quoteMessage(taskId: taskId, source: source, followUpId: followUpId, text: text, for: conversationId) {
            onQuoteFocused?()
        }
    }

    // MARK: - 观察与合流刷新

    private func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        observeNextChange()
    }

    private func observeNextChange() {
        guard isObserving else { return }
        withObservationTracking {
            _ = model.hiddenCount
            _ = model.displayRows
            _ = model.pendingStartDate
            _ = model.latestUserKey
            _ = model.pendingCount
            _ = model.arrivedReplyId
            _ = mirror.bots
            _ = mirror.groups
            _ = mirror.surfaces
            _ = mirror.subagentsByBot
            _ = mirror.isRexInstalled
            if mirror.target(for: conversationId)?.group != nil {
                _ = mirror.tasksByConversation[conversationId]
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleSync()
            }
        }
    }

    private func scheduleSync() {
        guard isObserving, !hasScheduledSync else { return }
        hasScheduledSync = true
        Task { @MainActor [weak self] in
            guard let self, self.isObserving else { return }
            self.hasScheduledSync = false
            self.applyDataAndScrollTriggers(isInitialLoad: false)
            self.observeNextChange()
        }
    }

    private func applyDataAndScrollTriggers(isInitialLoad: Bool, forceReconfigureAll: Bool = false) {
        let target = mirror.target(for: conversationId)
        let rows = model.displayRows
        let hiddenCount = model.hiddenCount
        let mentionNames = mirror.bots.map(\.name)

        var nextItems: [ListItem] = []
        nextItems.reserveCapacity(rows.count + 3)
        var itemsToReconfigure: [ListItem] = []
        var nextSnapshots: [String: RowSnapshot] = Dictionary(minimumCapacity: rows.count)

        if hiddenCount > 0 {
            nextItems.append(.loadEarlier)
            if forceReconfigureAll || lastLoadEarlierCount != hiddenCount {
                itemsToReconfigure.append(.loadEarlier)
            }
        }
        lastLoadEarlierCount = hiddenCount

        for (index, row) in rows.enumerated() {
            let isFirst = hiddenCount == 0 && index == 0
            let senderBot = senderBot(for: row)
            let surface: BotSurface? = if case .a2uiSurface(let sid) = row.kind { mirror.surface(id: sid) } else { nil }
            let rowMentions: [String] = if case .groupReply = row.kind { mentionNames } else { [] }
            let isProcessExpanded = row.kind.replyId.map(expandedProcessReplyIds.contains) ?? false
            let isUserExpanded: Bool = if case .userMessage = row.kind { expandedUserMessageRowIds.contains(row.id) } else { false }

            let snap = RowSnapshot(
                row: row,
                isFirst: isFirst,
                senderBot: senderBot,
                surface: surface,
                mentionNames: rowMentions,
                isProcessExpanded: isProcessExpanded,
                isUserMessageExpanded: isUserExpanded,
                dynamicTypeSize: dynamicTypeSize
            )
            nextSnapshots[row.id] = snap
            let listItem = ListItem.row(row.id)
            nextItems.append(listItem)
            if forceReconfigureAll || rowSnapshots[row.id] != snap {
                itemsToReconfigure.append(listItem)
            }
        }

        // 条件尾部行：空闲时不在 snapshot 中，消除 1pt EmptyView 占位
        var tailItemsChanged = false
        switch target {
        case .bot(let bot):
            let subagents = mirror.subagents(for: bot)
            let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
            let pendingStart = model.pendingStartDate
            if pendingStart != nil {
                nextItems.append(.tailThinking)
                if forceReconfigureAll || lastTailThinkingStart != pendingStart || (lastSubagentSignature.isEmpty != subagents.isEmpty) {
                    itemsToReconfigure.append(.tailThinking)
                }
            }
            if !subagents.isEmpty {
                nextItems.append(.tailSubagents)
                if forceReconfigureAll || lastSubagentSignature != subagents || lastTailShowsRex != showsRex {
                    itemsToReconfigure.append(.tailSubagents)
                }
            }
            tailItemsChanged = (lastTailThinkingStart != pendingStart) || (lastSubagentSignature != subagents)
            lastTailThinkingStart = pendingStart
            lastSubagentSignature = subagents
            lastTailShowsRex = showsRex
            lastGroupBusyIds = []

        case .group(let group):
            let busyIds = mirror.busyMembers(of: group).map(\.bot.id)
            if !busyIds.isEmpty {
                nextItems.append(.tailGroupTyping)
                if forceReconfigureAll || lastGroupBusyIds != busyIds {
                    itemsToReconfigure.append(.tailGroupTyping)
                }
            }
            tailItemsChanged = (lastGroupBusyIds != busyIds)
            lastTailThinkingStart = nil
            lastSubagentSignature = []
            lastGroupBusyIds = busyIds

        case nil:
            lastTailThinkingStart = nil
            lastSubagentSignature = []
            lastGroupBusyIds = []
        }

        if swipeQuoteController.activeQuoteId != nil {
            swipeQuoteController.cancelActiveSwipe()
        }
        let wasPinnedToBottom = scrollDriver.isPinnedToBottom
        let previousIds = Set(dataSource.snapshot().itemIdentifiers)
        rowSnapshots = nextSnapshots

        var snapshot = NSDiffableDataSourceSnapshot<Section, ListItem>()
        snapshot.appendSections([.main])
        snapshot.appendItems(nextItems, toSection: .main)
        let validReconfigure = itemsToReconfigure.filter { previousIds.contains($0) }
        if !validReconfigure.isEmpty {
            snapshot.reconfigureItems(validReconfigure)
        }
        dataSource.apply(snapshot, animatingDifferences: false)

        if isInitialLoad {
            lastUserKey = model.latestUserKey
            lastPendingCount = model.pendingCount
            lastArrivedReplyId = model.arrivedReplyId
            return
        }

        let newUserKey = model.latestUserKey
        let newPendingCount = model.pendingCount
        let newArrivedReplyId = model.arrivedReplyId

        let userMessageAdded = newUserKey != nil && newUserKey != lastUserKey
        let pendingIncreased = newPendingCount > lastPendingCount
        let replyArrived = newArrivedReplyId != nil && newArrivedReplyId != lastArrivedReplyId

        lastUserKey = newUserKey
        lastPendingCount = newPendingCount
        lastArrivedReplyId = newArrivedReplyId

        guard scrollDriver.hasAppeared else { return }

        if userMessageAdded || pendingIncreased {
            scrollDriver.scrollToBottom(interruptMomentum: false)
        } else if replyArrived, let replyId = newArrivedReplyId {
            let replyRowIds = rows.filter { $0.scrollReplyId == replyId }.map(\.id)
            scrollDriver.handleArrivedReply(replyId, rowIds: replyRowIds)
        } else if wasPinnedToBottom && (tailItemsChanged || forceReconfigureAll) {
            scrollDriver.followBottomAfterContentGrowth(animated: !forceReconfigureAll)
        }
    }

    private func toggleProcess(_ replyId: String) {
        if expandedProcessReplyIds.contains(replyId) {
            expandedProcessReplyIds.remove(replyId)
        } else {
            expandedProcessReplyIds.insert(replyId)
        }
        applyDataAndScrollTriggers(isInitialLoad: false)
    }

    private func toggleUserMessageExpanded(_ rowId: String) {
        if expandedUserMessageRowIds.contains(rowId) {
            expandedUserMessageRowIds.remove(rowId)
        } else {
            expandedUserMessageRowIds.insert(rowId)
        }
        applyDataAndScrollTriggers(isInitialLoad: false)
    }

    private func senderBot(for row: TranscriptDisplayRow) -> Bot? {
        switch row.kind {
        case .botPill(let senderId, _, _), .groupReply(_, let senderId, _, _, _, _, _):
            return mirror.bots.first { $0.id == senderId }
        case .notice(let task) where task.isGroupMemberTask:
            return mirror.bots.first { $0.id == task.botId }
        default:
            return nil
        }
    }

    isolated deinit {
        isObserving = false
    }
}
