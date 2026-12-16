import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 原生 UICollectionView 对话流列表控制器：
/// - 用 `UIHostingConfiguration` 100% 复用 `LuluBotDesign` 行渲染与 `Equatable` 隔离，回复正文用原生 `TranscriptMarkdownView`
/// - 行高显示前精确算出（`ChatTranscriptRowHeights`，与 Mac 同一思路），不做自适应估高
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
        /// 列表最后一项（其后没有尾行）：底部加列表留白
        var isLast = false
        let senderBot: Bot?
        let surface: BotSurface?
        /// 历史归档卡片只读渲染
        let isSurfaceReadOnly: Bool
        let mentionNames: [String]
        let isRowExpanded: Bool
        let dynamicTypeSize: DynamicTypeSize
    }

    /// 尾行的相邻关系：决定它的顶部留白与是否加列表底部留白
    private struct TailLayout: Equatable {
        let previous: TranscriptBlock?
        let isLast: Bool
    }

    /// 对话正文字号档位
    static let chatFontSize = ChatFontSize.mobile

    let session: EngineSession
    let conversationId: String
    let model: BotConversationModel
    var onQuoteFocused: (() -> Void)?
    /// 在底部继续上拉过阈值后松手：开启新话题（nil 时不启用，如群聊）
    var onPullToNewTopic: (() -> Void)?
    /// 上拉时浮在消息下方的提示
    private let pullHintLabel = UILabel()
    /// 当前是否已拉过阈值（越过时震一下）
    private var isPullArmed = false
    /// 本次上拉已触发并正在淡出提示（回弹帧不再覆盖其透明度）
    private var isPullHintFadingOut = false
    /// 上一次看到的最新新话题分割线行 ID（新增分割线时平滑跟底露出）
    private var lastContextResetRowId: String?
    /// 触发后提示淡出的时长（秒）
    private static let pullHintFadeDuration: TimeInterval = 0.18
    /// 拉过阈值时提示弹一下的放大倍数
    private static let pullHintArmedPopScale: CGFloat = 1.12
    /// 弹回原大小的弹簧时长（秒）
    private static let pullHintPopDuration: TimeInterval = 0.35
    /// 弹回的弹簧阻尼（越小回弹越明显）
    private static let pullHintPopDamping: CGFloat = 0.5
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
    private var expandedRowIds: Set<String> = []
    /// 本次刷新由用户点击展开 / 收起触发的行 ID（保持该行锚定在原地，禁止自动滚底与隐式动画抖动）
    private var pendingToggledRowId: String?
    /// 最近一次用户切换展开/收起的行（防止紧随其后的渲染高度微调把视口强拉到底部）
    private var lastToggledItem: ListItem?
    private var rowSnapshots: [String: RowSnapshot] = [:]
    /// 当前列表项顺序：尾行的顶部留白取决于上一项
    private var items: [ListItem] = []
    /// 尾行上一次的相邻关系（上一块、是否末项），变化时重配该尾行
    private var lastTailLayouts: [ListItem: TailLayout] = [:]
    private let rowHeights = ChatTranscriptRowHeights<ListItem>()
    private var pendingRenderedHeights: [ListItem: CGFloat] = [:]
    private var lastLoadEarlierCount: Int = 0
    /// 上一次「加载更早」的忙碌状态，变化时需要重配按钮
    private var lastLoadEarlierLoading: Bool = false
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

    // MARK: - 上拉开启新话题

    private func setupPullHint() {
        pullHintLabel.font = .preferredFont(forTextStyle: .footnote)
        pullHintLabel.adjustsFontForContentSizeCategory = true
        pullHintLabel.textColor = .secondaryLabel
        pullHintLabel.textAlignment = .center
        pullHintLabel.alpha = 0
        collectionView.addSubview(pullHintLabel)
        scrollDriver.onBottomOverscroll = { [weak self] distance, isDragging in
            self?.updatePullHint(distance, isDragging: isDragging)
        }
        scrollDriver.onBottomOverscrollReleased = { [weak self] _, willTrigger in
            self?.handlePullReleased(willTrigger: willTrigger)
        }
        scrollDriver.onPullToNewTopicTriggered = { [weak self] in
            self?.onPullToNewTopic?()
        }
    }

    /// 提示放在消息下方露出的空白里，随拉动距离渐显；拉过阈值时换文案并震一下
    private func updatePullHint(_ distance: CGFloat, isDragging: Bool) {
        if isDragging {
            isPullHintFadingOut = false
        }
        if isPullHintFadingOut {
            if distance <= 0 {
                isPullHintFadingOut = false
            }
            return
        }
        guard onPullToNewTopic != nil, distance > 0 else {
            pullHintLabel.alpha = 0
            if isPullArmed {
                isPullArmed = false
                pullHintLabel.attributedText = Self.pullHintText(armed: false, font: pullHintLabel.font)
            }
            return
        }
        let armed = isDragging && PullToNewTopic.shouldTrigger(overscroll: Double(distance))
        if armed != isPullArmed {
            isPullArmed = armed
            pullHintLabel.attributedText = Self.pullHintText(armed: armed, font: pullHintLabel.font)
            if armed {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                // 变成品牌色的同时弹一下，提示松手即触发
                pullHintLabel.transform = CGAffineTransform(scaleX: Self.pullHintArmedPopScale, y: Self.pullHintArmedPopScale)
                UIView.animate(withDuration: Self.pullHintPopDuration, delay: 0, usingSpringWithDamping: Self.pullHintPopDamping, initialSpringVelocity: 0) {
                    self.pullHintLabel.transform = .identity
                }
            }
        } else if pullHintLabel.attributedText == nil {
            pullHintLabel.attributedText = Self.pullHintText(armed: armed, font: pullHintLabel.font)
        }
        pullHintLabel.alpha = CGFloat(PullToNewTopic.progress(overscroll: Double(distance)))
        let height = pullHintLabel.font.lineHeight
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        // 用 bounds + center 定位，弹动的 transform 不影响位置
        pullHintLabel.bounds = CGRect(x: 0, y: 0, width: collectionView.bounds.width, height: height)
        pullHintLabel.center = CGPoint(x: collectionView.bounds.midX, y: visibleBottom - distance / 2)
    }

    /// 提示文案：未到阈值为灰色「上拉开启新话题」；到阈值为品牌色图标加「松手开启新话题」
    private static func pullHintText(armed: Bool, font: UIFont) -> NSAttributedString {
        guard armed else {
            return NSAttributedString(
                string: L("上拉开启新话题", "Pull Up to Start a New Topic"),
                attributes: [.font: font, .foregroundColor: UIColor.secondaryLabel]
            )
        }
        let color = BrandTheme.uiAccent
        let text = NSMutableAttributedString()
        if let image = UIImage(systemName: "plus.bubble.fill", withConfiguration: UIImage.SymbolConfiguration(font: font))?
            .withTintColor(color, renderingMode: .alwaysOriginal) {
            text.append(NSAttributedString(attachment: NSTextAttachment(image: image)))
            text.append(NSAttributedString(string: " "))
        }
        text.append(NSAttributedString(
            string: L("松手开启新话题", "Release to Start a New Topic"),
            attributes: [.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: color]
        ))
        return text
    }

    private func handlePullReleased(willTrigger: Bool) {
        isPullArmed = false
        guard onPullToNewTopic != nil, willTrigger else {
            pullHintLabel.attributedText = Self.pullHintText(armed: false, font: pullHintLabel.font)
            return
        }
        isPullHintFadingOut = true
        UIView.animate(withDuration: Self.pullHintFadeDuration) {
            self.pullHintLabel.alpha = 0
        } completion: { [weak self] _ in
            guard let self, !self.isPullArmed else { return }
            self.pullHintLabel.attributedText = Self.pullHintText(armed: false, font: self.pullHintLabel.font)
        }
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
        // 逐行给出精确高度（不估高）：首次贴底即准确，翻看历史不因行高修正而跳动
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .vertical
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.estimatedItemSize = .zero

        collectionView = UICollectionView(frame: view.bounds, collectionViewLayout: layout)
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.backgroundColor = .clear
        collectionView.alwaysBounceVertical = true
        // 关闭延迟内容触摸：避免 iOS 27 的 UIGestureDelayedEventComponentDispatcher 对正文链接重复派发两次 touchesEnded
        collectionView.delaysContentTouches = false
        collectionView.keyboardDismissMode = .interactive
        collectionView.contentInsetAdjustmentBehavior = .automatic
        // 顶部导航与底部悬浮输入栏下统一采用原生柔边虚化（上下对齐、双端一致）
        collectionView.topEdgeEffect.style = .soft
        collectionView.bottomEdgeEffect.style = .soft
        scrollDriver.onCellDidEndDisplaying = { [weak self] cell in
            self?.swipeQuoteController.resetCellIfNeeded(cell, quoteId: nil)
        }
        scrollDriver.itemSize = { [weak self] indexPath in self?.itemSize(at: indexPath) ?? .zero }
        scrollDriver.cellMenuConfiguration = { [weak self] collectionView, indexPaths, point in
            self?.cellMenuConfiguration(in: collectionView, indexPaths: indexPaths, point: point)
        }
        scrollDriver.cellMenuPreview = { [weak self] configuration in
            self?.targetedPreview(for: configuration)
        }
        scrollDriver.attach(collectionView)
        swipeQuoteController.attach(to: collectionView)
        setupPullHint()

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

    /// 对话流里的链接：Artifact 与文件在应用内打开，其余交给系统；返回是否已处理
    private func handleOpenURL(_ url: URL) -> Bool {
        if let artifact = ArtifactReference.parse(url) {
            onOpenArtifact?(artifact)
            return true
        }
        guard url.isFileURL else { return false }
        Task { await RemoteMedia.previewRemote(url) }
        return true
    }

    private func configure(cell: UICollectionViewListCell, for item: ListItem) {
        if let markdown = markdownConfiguration(for: item) {
            // 回复正文走原生 Markdown 视图（与 Mac 同一份实现）
            cell.contentConfiguration = ReplyMarkdownContentConfiguration(
                markdown: markdown,
                topPadding: topMargin(for: item),
                horizontalMargin: DS.Spacing.xxl,
                onOpenURL: { [weak self] url in
                    if self?.handleOpenURL(url) != true { UIApplication.shared.open(url) }
                }
            )
        } else if let content = hostedContent(for: item) {
            // 按理想高度排版并上报：行高与预先测量不一致时（图片加载完、卡片状态变化等）修正该行
            let reported = content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { [weak self] height in
                    self?.reportRenderedHeight(height, for: item)
                }
            cell.contentConfiguration = UIHostingConfiguration { reported }
                .margins(.top, topMargin(for: item))
                .margins(.leading, DS.Spacing.xxl)
                .margins(.trailing, DS.Spacing.xxl)
                .margins(.bottom, 0)
                .minSize(width: nil, height: 0)
        } else {
            cell.contentConfiguration = nil
        }

        var bg = UIBackgroundConfiguration.clear()
        bg.backgroundColor = .clear
        cell.backgroundConfiguration = bg

        let itemQuoteId: String? = if case .row(let rowId) = item { rowSnapshots[rowId]?.row.quoteGroupId } else { nil }
        swipeQuoteController.resetCellIfNeeded(cell, quoteId: itemQuoteId)
    }

    /// 列表项参与块间距的描述（「加载更早」不参与）
    private func block(for item: ListItem, in snapshots: [String: RowSnapshot]) -> TranscriptBlock? {
        switch item {
        case .row(let rowId): snapshots[rowId]?.row.block
        case .tailThinking: .thinking
        case .tailSubagents: .subagents
        case .tailGroupTyping: .groupTyping
        case .loadEarlier: nil
        }
    }

    /// 顶部留白：首项为列表顶部留白，尾行按与上一块的块间距（测量与显示共用，与 Mac `topPadding` 同一函数）
    private func topMargin(for item: ListItem) -> CGFloat {
        switch item {
        case .loadEarlier:
            return DS.TranscriptGap.listTop
        case .row(let rowId):
            return rowSnapshots[rowId]?.isFirst == true ? DS.TranscriptGap.listTop : 0
        case .tailThinking, .tailSubagents, .tailGroupTyping:
            guard let block = block(for: item, in: rowSnapshots), let index = items.firstIndex(of: item) else { return 0 }
            return TranscriptSpacing.topPadding(after: index > 0 ? self.block(for: items[index - 1], in: rowSnapshots) : nil, for: block)
        }
    }

    /// 底部留白：只有列表最后一项加列表底部留白
    private func bottomInset(for item: ListItem) -> CGFloat {
        let isLast: Bool = switch item {
        case .row(let rowId): rowSnapshots[rowId]?.isLast == true
        case .tailThinking, .tailSubagents, .tailGroupTyping: items.last == item
        case .loadEarlier: false
        }
        return isLast ? TranscriptSpacing.listBottomInset(after: block(for: item, in: rowSnapshots)) : 0
    }

    private func markdownConfiguration(for item: ListItem) -> TranscriptMarkdownView.Configuration? {
        guard case .row(let rowId) = item, let snap = rowSnapshots[rowId], case .replyMarkdown(_, let markdown) = snap.row.kind else { return nil }
        return .init(
            markdown: markdown,
            chatFontSize: Self.chatFontSize,
            proactiveBar: snap.row.proactiveBar,
            bottomPadding: snap.row.bottomPadding + bottomInset(for: item),
            mentionNames: snap.mentionNames
        )
    }

    /// SwiftUI 托管行的内容（单元格显示与离屏测高共用同一份视图），末项带列表底部留白
    private func hostedContent(for item: ListItem) -> AnyView? {
        let inset = bottomInset(for: item)
        return rowContent(for: item).map { AnyView($0.padding(.bottom, inset)) }
    }

    private func rowContent(for item: ListItem) -> AnyView? {
        let openURLAction = OpenURLAction { [weak self] url in
            self?.handleOpenURL(url) == true ? .handled : .systemAction
        }
        switch item {
        case .loadEarlier:
            let hiddenCount = model.hiddenCount
            return AnyView(
                LoadEarlierButton(hiddenCount: hiddenCount, isLoading: model.isLoadingEarlier) { [weak self] in
                    self?.model.loadMore()
                }
                .dynamicTypeSize(dynamicTypeSize)
            )

        case .row(let rowId):
            guard let snap = rowSnapshots[rowId] else { return nil }
            return AnyView(
                ChatRowCell(
                    row: snap.row,
                    senderBot: snap.senderBot,
                    surface: snap.surface,
                    isSurfaceReadOnly: snap.isSurfaceReadOnly,
                    mentionNames: snap.mentionNames,
                    chatFontSize: Self.chatFontSize,
                    isRowExpanded: snap.isRowExpanded,
                    availableRowWidth: max(1, collectionView.bounds.width - 2 * DS.Spacing.xxl),
                    onToggleRowExpanded: { [weak self] id in self?.toggleRowExpanded(id) },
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
            )

        case .tailThinking:
            guard let bot = mirror.target(for: conversationId)?.bot,
                  let startedAt = model.pendingStartDate else { return nil }
            return AnyView(
                ChatThinkingTailView(mirror: mirror, bot: bot, startedAt: startedAt)
                    .dynamicTypeSize(dynamicTypeSize)
            )

        case .tailSubagents:
            guard let bot = mirror.target(for: conversationId)?.bot else { return nil }
            let subagents = mirror.subagents(for: bot)
            let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
            return AnyView(
                SubagentActivityPanel(
                    subagents: subagents,
                    agent: { [mirror] in mirror.agent(for: $0) },
                    onStop: { [session] in session.perform(.stopSubagent(name: $0.name)) }
                ) { [session] subagent in
                    if showsRex {
                        SubagentPanelActionButton(
                            systemName: SessionTerminalEntry.symbolName,
                            accessibilityLabel: L("用 Rex 打开", "Open in Rex"),
                            help: L("用 Rex 打开", "Open in Rex")
                        ) {
                            session.openInRex(bot, subagentName: subagent.name)
                        }
                    }
                }
                .dynamicTypeSize(dynamicTypeSize)
            )

        case .tailGroupTyping:
            guard let group = mirror.target(for: conversationId)?.group else { return nil }
            let busy = mirror.busyMembers(of: group)
            return AnyView(
                VStack(alignment: .leading, spacing: DS.Spacing.md) {
                    ForEach(busy, id: \.bot.id) { GroupTypingRow(bot: $0.bot) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .dynamicTypeSize(dynamicTypeSize)
            )
        }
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

    // MARK: - 回复长按菜单

    /// 长按回复任意一行：按 quoteGroupId 归到整条回复，菜单作用于整条回复
    private func cellMenuConfiguration(
        in _: UICollectionView,
        indexPaths: [IndexPath],
        point _: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first,
              let source = replyMenuSource(at: indexPath) else { return nil }
        return UIContextMenuConfiguration(identifier: source.replyId as NSString, previewProvider: nil) { [weak self] _ in
            self?.replyMenu(for: source)
        }
    }

    private func replyMenuSource(at indexPath: IndexPath) -> ReplyMenuSource? {
        guard case .row(let rowId) = dataSource.itemIdentifier(for: indexPath),
              let snap = rowSnapshots[rowId],
              let replyId = snap.row.replyMenuId else { return nil }
        return model.replyMenuSources[replyId]
    }

    /// 菜单项顺序固定：拷贝 / 引用 / 选择文本 / 查看过程（无过程或无引用时不显示对应项）
    private func replyMenu(for source: ReplyMenuSource) -> UIMenu {
        var elements: [MenuElement] = []
        if source.showsCopy {
            elements.append(.action(title: L("拷贝", "Copy"), icon: .systemImage("doc.on.doc")) {
                copyToPasteboard(source.text)
            })
        }
        if source.showsQuote {
            elements.append(.action(title: L("引用", "Quote"), icon: .systemImage(InlineToken.quoteSymbol)) { [weak self] in
                Task { @MainActor [weak self] in self?.quoteMessage(quoteId: source.replyId) }
            })
        }
        if source.showsSelectText {
            elements.append(.action(title: L("选择文本", "Select Text"), icon: .systemImage("text.cursor")) { [weak self] in
                Task { @MainActor [weak self] in self?.beginTextSelection(replyId: source.replyId) }
            })
        }
        if let process = source.process {
            elements.append(.action(title: L("查看过程", "Show process"), icon: .systemImage(ReplyProcessInfo.symbolName)) { [weak self] in
                Task { @MainActor [weak self] in self?.presentProcessDetail(process) }
            })
        }
        return NativeMenuBuilder.uiMenu(MenuModel(elements: elements))
    }

    /// 一条回复拆成多行时，把可见的同组行拼成整体预览，避免只高亮其中一段
    private func targetedPreview(for configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let replyId = configuration.identifier as? String else { return nil }
        let indexPaths = collectionView.indexPathsForVisibleItems
            .filter { replyMenuSource(at: $0)?.replyId == replyId }
            .sorted()
        let cells = indexPaths.compactMap { collectionView.cellForItem(at: $0) }
        guard let firstCell = cells.first else { return nil }
        guard cells.count > 1 else { return UITargetedPreview(view: firstCell) }

        let union = cells.reduce(CGRect.null) { $0.union($1.frame) }
        let container = UIView(frame: CGRect(origin: .zero, size: union.size))
        container.backgroundColor = .clear
        for cell in cells {
            guard let snapshot = cell.snapshotView(afterScreenUpdates: true) else { continue }
            snapshot.frame = cell.frame.offsetBy(dx: -union.minX, dy: -union.minY)
            container.addSubview(snapshot)
        }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = .clear
        let target = UIPreviewTarget(
            container: collectionView,
            center: CGPoint(x: union.midX, y: union.midY)
        )
        return UITargetedPreview(view: container, parameters: parameters, target: target)
    }

    /// 菜单「选择文本」：定位到该回复的正文行，程序化全选并让系统选择菜单接管
    private func beginTextSelection(replyId: String) {
        guard let row = model.displayRows.first(where: { row in
            row.kind.replyId == replyId && isReplyMarkdown(row.kind)
        }) else { return }
        let item = ListItem.row(row.id)
        // 等上下文菜单收起后再进入划词，避免两套系统菜单互相打断
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, let indexPath = self.dataSource.indexPath(for: item) else { return }
            if self.collectionView.cellForItem(at: indexPath) == nil {
                self.collectionView.scrollToItem(at: indexPath, at: .centeredVertically, animated: false)
                self.collectionView.layoutIfNeeded()
            }
            guard let cell = self.collectionView.cellForItem(at: indexPath),
                  let markdownView = Self.firstTranscriptMarkdownView(in: cell) else { return }
            markdownView.beginTextSelection()
        }
    }

    private func isReplyMarkdown(_ kind: TranscriptDisplayRow.Kind) -> Bool {
        if case .replyMarkdown = kind { return true }
        return false
    }

    private static func firstTranscriptMarkdownView(in view: UIView) -> TranscriptMarkdownView? {
        if let found = view as? TranscriptMarkdownView { return found }
        for subview in view.subviews {
            if let found = firstTranscriptMarkdownView(in: subview) { return found }
        }
        return nil
    }

    private func presentProcessDetail(_ process: ReplyProcessInfo) {
        let host = UIHostingController(
            rootView: TaskProcessDetailSheet(process: process).dynamicTypeSize(dynamicTypeSize)
        )
        // 过程详情用中等/全高可调的 sheet，与 Mac 的 popover 语义一致
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        present(host, animated: true)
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
            _ = model.hasEarlierMessages
            _ = model.isLoadingEarlier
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

        if model.hasEarlierMessages {
            nextItems.append(.loadEarlier)
            if forceReconfigureAll || lastLoadEarlierCount != hiddenCount || lastLoadEarlierLoading != model.isLoadingEarlier {
                itemsToReconfigure.append(.loadEarlier)
            }
        }
        lastLoadEarlierCount = hiddenCount
        lastLoadEarlierLoading = model.isLoadingEarlier

        for (index, row) in rows.enumerated() {
            let isFirst = hiddenCount == 0 && index == 0
            let senderBot = senderBot(for: row)
            let surfaceId: String? = if case .a2uiSurface(let sid) = row.kind { sid } else { nil }
            let surface = surfaceId.flatMap { model.surface(id: $0) }
            let rowMentions: [String] = row.isGroupMember ? mentionNames : []
            let isRowExpanded: Bool = switch row.kind {
            case .userMessage: expandedRowIds.contains(row.id)
            default: false
            }

            let snap = RowSnapshot(
                row: row,
                isFirst: isFirst,
                senderBot: senderBot,
                surface: surface,
                isSurfaceReadOnly: surfaceId.map { model.isArchivedSurface(id: $0) } ?? false,
                mentionNames: rowMentions,
                isRowExpanded: isRowExpanded,
                dynamicTypeSize: dynamicTypeSize
            )
            nextSnapshots[row.id] = snap
            nextItems.append(.row(row.id))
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
                if forceReconfigureAll || lastTailThinkingStart != pendingStart {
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

        // 末项与尾行相邻关系定下来后再比对：末行要加列表底部留白，尾行的顶部留白取决于上一块
        if case .row(let lastId) = nextItems.last { nextSnapshots[lastId]?.isLast = true }
        for row in rows where forceReconfigureAll || rowSnapshots[row.id] != nextSnapshots[row.id] {
            itemsToReconfigure.append(.row(row.id))
        }
        var nextTailLayouts: [ListItem: TailLayout] = [:]
        for (index, item) in nextItems.enumerated() {
            switch item {
            case .tailThinking, .tailSubagents, .tailGroupTyping:
                let layout = TailLayout(
                    previous: index > 0 ? block(for: nextItems[index - 1], in: nextSnapshots) : nil,
                    isLast: index == nextItems.count - 1
                )
                nextTailLayouts[item] = layout
                if lastTailLayouts[item] != layout, !itemsToReconfigure.contains(item) { itemsToReconfigure.append(item) }
            case .loadEarlier, .row:
                break
            }
        }
        lastTailLayouts = nextTailLayouts

        if swipeQuoteController.activeQuoteId != nil {
            swipeQuoteController.cancelActiveSwipe()
        }
        let wasPinnedToBottom = scrollDriver.isPinnedToBottom
        let previousIds = Set(dataSource.snapshot().itemIdentifiers)
        rowSnapshots = nextSnapshots
        items = nextItems
        if forceReconfigureAll { rowHeights.invalidateAll() } else { rowHeights.invalidate(itemsToReconfigure) }
        // 用户主动展开 / 收起：锚定被点击行并关闭隐式动画，避免贴底跟滚与重排产生抖动
        let toggledRowId = pendingToggledRowId
        pendingToggledRowId = nil
        let isUserToggle = toggledRowId != nil
        let anchor: VisibleAnchor? = if let toggledRowId {
            anchor(for: .row(toggledRowId)) ?? visibleAnchor()
        } else if wasPinnedToBottom || isInitialLoad {
            nil
        } else {
            visibleAnchor()
        }

        var snapshot = NSDiffableDataSourceSnapshot<Section, ListItem>()
        snapshot.appendSections([.main])
        snapshot.appendItems(nextItems, toSection: .main)
        let validReconfigure = itemsToReconfigure.filter { previousIds.contains($0) }
        if !validReconfigure.isEmpty {
            snapshot.reconfigureItems(validReconfigure)
        }
        let applyUpdate = {
            self.dataSource.apply(snapshot, animatingDifferences: false)
            // 就地重配的行不会触发布局重算，行高要显式刷新
            if !validReconfigure.isEmpty { self.collectionView.collectionViewLayout.invalidateLayout() }
            if let anchor { self.restore(anchor) }
        }
        if isUserToggle {
            UIView.performWithoutAnimation(applyUpdate)
        } else {
            applyUpdate()
        }

        let newContextResetRowId = rows.last {
            if case .reset = $0.kind { return true }
            return false
        }?.id

        if isInitialLoad {
            lastUserKey = model.latestUserKey
            lastPendingCount = model.pendingCount
            lastArrivedReplyId = model.arrivedReplyId
            lastContextResetRowId = newContextResetRowId
            return
        }

        let newUserKey = model.latestUserKey
        let newPendingCount = model.pendingCount
        let newArrivedReplyId = model.arrivedReplyId

        let userMessageAdded = newUserKey != nil && newUserKey != lastUserKey
        let pendingIncreased = newPendingCount > lastPendingCount
        let replyArrived = newArrivedReplyId != nil && newArrivedReplyId != lastArrivedReplyId
        let contextResetAdded = newContextResetRowId != nil && newContextResetRowId != lastContextResetRowId

        lastUserKey = newUserKey
        lastPendingCount = newPendingCount
        lastArrivedReplyId = newArrivedReplyId
        lastContextResetRowId = newContextResetRowId

        guard scrollDriver.hasAppeared else { return }

        if userMessageAdded || pendingIncreased {
            lastToggledItem = nil
            scrollDriver.scrollToBottom(interruptMomentum: false)
        } else if replyArrived, let replyId = newArrivedReplyId {
            let replyRowIds = rows.filter { $0.scrollReplyId == replyId }.map(\.id)
            scrollDriver.handleArrivedReply(replyId, rowIds: replyRowIds)
        } else if wasPinnedToBottom && !isUserToggle && (contextResetAdded || tailItemsChanged || forceReconfigureAll) {
            scrollDriver.followBottomAfterContentGrowth(animated: !forceReconfigureAll)
        }
    }

    // MARK: - 行高

    private func itemSize(at indexPath: IndexPath) -> CGSize {
        let width = collectionView.bounds.width
        guard width > 0, let item = dataSource.itemIdentifier(for: indexPath) else { return CGSize(width: max(1, width), height: 1) }
        let contentWidth = max(1, width - 2 * DS.Spacing.xxl)
        let height = rowHeights.height(for: item, width: width, contentWidth: contentWidth) { [self] item in
            if let markdown = markdownConfiguration(for: item) {
                return .height(topMargin(for: item) + TranscriptMarkdownView.height(for: markdown, width: contentWidth))
            }
            return hostedContent(for: item).map { .hosted($0, topMargin: topMargin(for: item)) }
        }
        return CGSize(width: width, height: height)
    }

    /// 托管行实际渲染高度与预先测量不一致时修正（合并到下一轮主线程，避免在布局过程中改布局）
    private func reportRenderedHeight(_ contentHeight: CGFloat, for item: ListItem) {
        let isFirstReport = pendingRenderedHeights.isEmpty
        pendingRenderedHeights[item] = topMargin(for: item) + contentHeight
        guard isFirstReport else { return }
        DispatchQueue.main.async { [weak self] in self?.applyRenderedHeights() }
    }

    private func applyRenderedHeights() {
        let reports = pendingRenderedHeights
        pendingRenderedHeights = [:]
        let changed = reports.filter { rowHeights.update($0.key, height: $0.value) }
        guard !changed.isEmpty, isViewLoaded else { return }
        let wasPinned = scrollDriver.isPinnedToBottom
        let toggledItem = lastToggledItem
        let involvesToggledRow = toggledItem.map { changed.keys.contains($0) } ?? false
        let anchor: VisibleAnchor? = if involvesToggledRow, let toggledItem {
            anchor(for: toggledItem) ?? visibleAnchor()
        } else if wasPinned {
            nil
        } else {
            visibleAnchor()
        }
        UIView.performWithoutAnimation {
            collectionView.collectionViewLayout.invalidateLayout()
            collectionView.layoutIfNeeded()
            if let anchor { restore(anchor) }
        }
        if wasPinned, !involvesToggledRow, scrollDriver.hasAppeared { scrollDriver.followBottomAfterContentGrowth(animated: false) }
    }

    // MARK: - 翻看历史时内容变化不跳动

    private struct VisibleAnchor {
        let item: ListItem
        let offsetFromItemTop: CGFloat
    }

    private func visibleAnchor() -> VisibleAnchor? {
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        let candidates = collectionView.indexPathsForVisibleItems.compactMap { indexPath -> (ListItem, CGRect)? in
            guard let item = dataSource.itemIdentifier(for: indexPath),
                  let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
            return (item, frame)
        }
        guard let first = candidates.filter({ $0.1.maxY > top }).min(by: { $0.1.minY < $1.1.minY }) else { return nil }
        return VisibleAnchor(item: first.0, offsetFromItemTop: top - first.1.minY)
    }

    private func anchor(for item: ListItem) -> VisibleAnchor? {
        guard let indexPath = dataSource.indexPath(for: item),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return VisibleAnchor(item: item, offsetFromItemTop: top - frame.minY)
    }

    private func restore(_ anchor: VisibleAnchor) {
        collectionView.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: anchor.item),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        let inset = collectionView.adjustedContentInset
        let rawY = frame.minY + anchor.offsetFromItemTop - inset.top
        let metrics = ScrollViewportMetrics(
            documentHeight: collectionView.contentSize.height,
            clipHeight: collectionView.bounds.height,
            insetTop: inset.top,
            insetBottom: inset.bottom,
            isFlipped: true
        )
        let targetY = TranscriptScrollGeometry.clampOriginY(rawY, for: metrics) ?? rawY
        guard abs(collectionView.contentOffset.y - targetY) > 0.5 else { return }
        collectionView.contentOffset.y = targetY
    }

    private func toggleRowExpanded(_ rowId: String) {
        if expandedRowIds.contains(rowId) {
            expandedRowIds.remove(rowId)
        } else {
            expandedRowIds.insert(rowId)
        }
        pendingToggledRowId = rowId
        lastToggledItem = .row(rowId)
        applyDataAndScrollTriggers(isInitialLoad: false)
    }

    private func senderBot(for row: TranscriptDisplayRow) -> Bot? {
        switch row.kind {
        case .botPill(let senderId, _, _), .groupSpeaker(_, let senderId):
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
