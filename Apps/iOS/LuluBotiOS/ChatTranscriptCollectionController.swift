import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 对话行 cell：始终保持透明背景，避免长按高亮 / 预览时露出列表单元格默认底色
@MainActor
final class TranscriptListCell: UICollectionViewListCell {
    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        var background = UIBackgroundConfiguration.clear()
        background.backgroundColor = .clear
        backgroundConfiguration = background
    }
}

/// 原生 UICollectionView 对话流列表控制器：
/// - 用 `UIHostingConfiguration` 100% 复用 `LuluBotDesign` 行渲染与 `Equatable` 隔离，回复正文用原生 `TranscriptMarkdownView`
/// - 行高显示前精确算出（`ChatTranscriptRowHeights`，与 Mac 同一思路），不做自适应估高
/// - 尾部思考态 / 子代理作为 diffable snapshot 的条件 item，空闲时不占位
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
    }

    /// 单个展示行的渲染快照（仅载荷变化时 reconfigure 对应 cell）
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
    let serverId: String
    let conversationId: String
    let model: BotConversationModel
    var onQuoteFocused: (() -> Void)?
    /// 在底部继续上拉过阈值后松手：清空上下文（nil 时不启用，如空话题、忙态或非默认话题）
    var onPullToClearContext: (() -> Void)? {
        didSet {
            if onPullToClearContext == nil, isViewLoaded {
                isPullArmed = false
                isPullHintFadingOut = false
                pullHintLabel.alpha = 0
            }
        }
    }
    /// 上拉时浮在消息下方的提示
    private let pullHintLabel = UILabel()
    /// 空对话页宿主（0 条消息且无尾行时居中展示，不拦截点击以保持点击收键盘）
    private var emptyStateHost: UIHostingController<AnyView>?
    /// 空对话页底部约束：随底部输入栏与键盘高度实时更新，保持居中于可见视口
    private var emptyStateBottomConstraint: NSLayoutConstraint?
    /// 最近一次底部输入栏/键盘遮挡高度
    private var lastBottomOverlayHeight: CGFloat = 0
    /// 最近一次渲染空对话页的 Bot 签名，未变化时跳过重建
    private var lastEmptyStateSignature: String?
    /// 当前是否已拉过阈值（越过时震一下）
    private var isPullArmed = false
    /// 本次上拉已触发并正在淡出提示（回弹帧不再覆盖其透明度）
    private var isPullHintFadingOut = false
    /// 上一次看到的最新清空上下文分割线行 ID（新增分割线时平滑跟底露出）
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
    /// 用户消息折叠展开集合（按行 ID 记录）
    private var expandedRowIds: Set<String> = []
    /// 长消息展开 / 收起时锁定的视口锚点：覆盖紧随其后的首轮异步行高回填，避免贴底跟滚把被点行顶出屏幕
    private var pendingExpandAnchor: VisibleAnchor?
    private var rowSnapshots: [String: RowSnapshot] = [:]
    /// 当前列表项顺序：尾行的顶部留白取决于上一项
    private var items: [ListItem] = []
    /// 尾行上一次的相邻关系（上一块、是否末项），变化时重配该尾行
    private var lastTailLayouts: [ListItem: TailLayout] = [:]
    private let rowHeights = ChatTranscriptRowHeights<ListItem>()
    private var pendingRenderedHeights: [ListItem: CGFloat] = [:]
    /// 最近一次长按菜单命中的行（预览与菜单定位以该行为准）
    private var activeMenuIndexPath: IndexPath?
    private var lastLoadEarlierCount: Int = 0
    /// 上一次「加载更早」的忙碌状态，变化时需要重配按钮
    private var lastLoadEarlierLoading: Bool = false
    private var lastTailThinkingStart: Date?
    private var lastSubagentSignature: [SubagentTerminalInfo] = []
    private var lastTailShowsRex: Bool = false
    private var lastUserKey: String?
    /// 上一次应用的展示行，用于识别冷缓存回填等正文内容变化（尾部条件行变化不计入）
    private var lastDisplayRows: [TranscriptDisplayRow] = []
    private var lastPendingCount: Int = 0
    private var lastArrivedReplyId: String?
    private var isObserving = false
    private var hasScheduledSync = false
    /// 等待视图出现后再执行的跳转定位目标（搜索命中进入会话时视图尚未完成首次贴底）
    private var pendingJumpTarget: TranscriptJumpTarget?
    /// 跨页回拉历史后定位的任务
    private var jumpTask: Task<Void, Never>?
    /// 等待跳转滚动动画结束后再叠加闪烁遮罩的时长
    private static let jumpFlashDelay: Duration = .milliseconds(320)
    /// 系统滚动边缘效果私有视图类名片段（按类名定位，系统改名时退化为原生行为）
    private static let edgeEffectViewClassName = "ScrollEdgeEffect"
    /// 系统推入转场挂在滚动边缘效果图层上的淡出动画键
    private static let edgeEffectFadeAnimationKey = "opacity"

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    init(
        session: EngineSession,
        serverId: String,
        conversationId: String,
        model: BotConversationModel,
        dynamicTypeSize: DynamicTypeSize
    ) {
        self.session = session
        self.serverId = serverId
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

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 系统推入转场会给顶部柔化挂一段淡出动画，转场完成回调后才移除（弹簧尾段加主线程繁忙时，柔化要晚 0.2～0.4s 才出现）；
        // 动画在本轮 runloop 挂上，下一轮移除，让柔化随页面一起滑入
        guard transitionCoordinator != nil else { return }
        DispatchQueue.main.async { [weak self] in
            self?.removeEdgeEffectTransitionFade()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scrollDriver.handleDidAppear()
        if let target = pendingJumpTarget {
            pendingJumpTarget = nil
            jump(to: target)
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        swipeQuoteController.cancelActiveSwipe()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollDriver.handleLayoutSubviews()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        scrollDriver.handleSafeAreaInsetsDidChange()
    }

    /// 移除系统挂在滚动边缘效果（含其子图层）上的转场淡出动画
    private func removeEdgeEffectTransitionFade() {
        func strip(_ layer: CALayer) {
            layer.removeAnimation(forKey: Self.edgeEffectFadeAnimationKey)
            layer.sublayers?.forEach(strip)
        }
        for container in collectionView.subviews {
            for effect in container.subviews
            where String(describing: type(of: effect)).contains(Self.edgeEffectViewClassName) {
                strip(effect.layer)
            }
        }
    }

    // MARK: - 上拉清空上下文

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
        scrollDriver.onPullToClearContextTriggered = { [weak self] in
            self?.onPullToClearContext?()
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
        guard onPullToClearContext != nil, distance > 0 else {
            pullHintLabel.alpha = 0
            if isPullArmed {
                isPullArmed = false
                pullHintLabel.attributedText = Self.pullHintText(armed: false, font: pullHintLabel.font)
            }
            return
        }
        let armed = isDragging && PullToClearContext.shouldTrigger(overscroll: Double(distance))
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
        pullHintLabel.alpha = CGFloat(PullToClearContext.progress(overscroll: Double(distance)))
        let height = pullHintLabel.font.lineHeight
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        // 用 bounds + center 定位，弹动的 transform 不影响位置
        pullHintLabel.bounds = CGRect(x: 0, y: 0, width: collectionView.bounds.width, height: height)
        pullHintLabel.center = CGPoint(x: collectionView.bounds.midX, y: visibleBottom - distance / 2)
    }

    /// 提示文案：未到阈值为灰色「上拉开启新话题」；到阈值为品牌色新话题图标加「松手开启新话题」（图标与「更多 › 开启新话题」一致）
    private static func pullHintText(armed: Bool, font: UIFont) -> NSAttributedString {
        guard armed else {
            return NSAttributedString(
                string: L("上拉开启新话题", "Pull Up for New Topic"),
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
            string: L("松手开启新话题", "Release for New Topic"),
            attributes: [.font: UIFont.systemFont(ofSize: font.pointSize, weight: .semibold), .foregroundColor: color]
        ))
        return text
    }

    private func handlePullReleased(willTrigger: Bool) {
        isPullArmed = false
        guard onPullToClearContext != nil, willTrigger else {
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
        lastBottomOverlayHeight = overlayHeightFromBottom
        emptyStateBottomConstraint?.constant = -overlayHeightFromBottom
        guard isViewLoaded else { return }
        scrollDriver.updateBottomOverlayHeight(overlayHeightFromBottom)
    }

    func scrollToBottomFromUserButton() {
        scrollDriver.scrollToBottom(interruptMomentum: true)
    }

    func jump(to target: TranscriptJumpTarget) {
        guard scrollDriver.hasAppeared else {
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
                guard !Task.isCancelled else { return }
                self.session.toast = L("未找到该消息", "Message not found")
                return
            }
            guard !Task.isCancelled else { return }
            self.finishJump(to: target, resolution: resolution)
        }
    }

    /// 同步空对话页：仅在会话存在且消息流为空（含无尾行）时展示，与 Mac 共用 `TranscriptEmptyState`
    private func syncEmptyState(target: ChatTarget?, isEmpty: Bool) {
        guard isEmpty, let bot = target?.bot else {
            if let host = emptyStateHost {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
                emptyStateHost = nil
                emptyStateBottomConstraint = nil
            }
            lastEmptyStateSignature = nil
            return
        }
        let signature = "\(bot.id)|\(bot.name)|\(bot.summary ?? "")|\(bot.avatar ?? "")|\(dynamicTypeSize)"
        if emptyStateHost != nil, lastEmptyStateSignature == signature { return }
        lastEmptyStateSignature = signature
        let root = AnyView(
            TranscriptEmptyState(bot: bot)
                .dynamicTypeSize(dynamicTypeSize)
                .environment(\.remoteFiles, session.remoteFiles)
        )
        if let host = emptyStateHost {
            host.rootView = root
            return
        }
        let host = UIHostingController(rootView: root)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        let bottom = host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -lastBottomOverlayHeight)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            bottom,
        ])
        host.didMove(toParent: self)
        emptyStateHost = host
        emptyStateBottomConstraint = bottom
    }

    /// 应用展开后的历史行并居中定位，再叠加一次短暂闪烁帮助感知
    private func finishJump(to target: TranscriptJumpTarget, resolution: (rowId: String, didExpandHistory: Bool)) {
        if resolution.didExpandHistory {
            applyDataAndScrollTriggers(isInitialLoad: false)
        }
        let resolvedId = model.resolveRowId(for: target) ?? resolution.rowId
        scrollDriver.jumpToRow(resolvedId)
        flashRow(resolvedId)
    }

    /// 在定位目标行上叠加短暂的品牌色高亮并淡出：长回复分片后覆盖同一回复（同 replyId）当前可见的全部续块
    private func flashRow(_ rowId: String) {
        guard dataSource.indexPath(for: .row(rowId)) != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.jumpFlashDelay)
            guard let self else { return }
            // 延迟期间列表可能刷新，按 rowId 重新解析当前行与所属回复
            guard let targetIndexPath = self.dataSource.indexPath(for: .row(rowId)),
                  let targetItem = self.dataSource.itemIdentifier(for: targetIndexPath),
                  case .row(let currentRowId) = targetItem else { return }
            let replyId = self.rowSnapshots[currentRowId]?.row.kind.replyId
            let targetIndexPaths = self.collectionView.indexPathsForVisibleItems.sorted().filter { indexPath in
                guard let item = self.dataSource.itemIdentifier(for: indexPath), case .row(let id) = item else { return false }
                if let replyId {
                    return self.rowSnapshots[id]?.row.kind.replyId == replyId
                }
                return id == currentRowId
            }
            for indexPath in targetIndexPaths {
                guard let cell = self.collectionView.cellForItem(at: indexPath) else { continue }
                self.addFlashOverlay(to: cell)
            }
        }
    }

    /// 给单个单元格叠加短暂品牌色高亮：正文行只框正文块容器（含行上下外补），不把列表首尾留白包进高亮
    private func addFlashOverlay(to cell: UICollectionViewCell) {
        let targetView = Self.markdownBlockView(in: cell) ?? cell.contentView
        let overlay = UIView(frame: targetView.convert(targetView.bounds, to: cell.contentView))
        overlay.isUserInteractionEnabled = false
        overlay.backgroundColor = BrandTheme.subtleTintFillUIColor
        overlay.layer.cornerRadius = DS.Radius.lg
        cell.contentView.addSubview(overlay)
        UIView.animate(withDuration: DS.Motion.jumpFlashDuration, delay: 0, options: [.curveEaseOut]) {
            overlay.alpha = 0
        } completion: { _ in
            overlay.removeFromSuperview()
        }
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
        collectionView.backgroundColor = DS.Surface.pageBackgroundUIColor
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
        let cellRegistration = UICollectionView.CellRegistration<TranscriptListCell, ListItem> { [weak self] cell, _, item in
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
        Task { await RemoteMedia.previewRemote(url, remoteFiles: session.remoteFiles) }
        return true
    }

    private func configure(cell: TranscriptListCell, for item: ListItem) {
        if let markdown = markdownConfiguration(for: item) {
            // 回复正文走原生 Markdown 视图（与 Mac 同一份实现）
            let row = effectiveRow(for: item)
            cell.contentConfiguration = ReplyMarkdownContentConfiguration(
                markdown: markdown,
                topMargin: topMargin(for: item),
                bottomMargin: bottomInset(for: item),
                blockTopPadding: row?.topPadding ?? 0,
                blockBottomPadding: row?.bottomPadding ?? 0,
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
            cell.contentConfiguration = UIHostingConfiguration {
                reported
            }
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
        case .loadEarlier: nil
        }
    }

    /// 行的实际外补：末行下外补按尾部留白取一半；末行后紧跟尾行时与尾行上留白平分间距
    private func effectiveRow(for item: ListItem) -> TranscriptDisplayRow? {
        guard case .row(let rowId) = item, let snap = rowSnapshots[rowId] else { return nil }
        return snap.row.resolvingTrailing(isLast: snap.isLast, followingWorkingBlock: snap.followingWorkingBlock)
    }

    /// 顶部留白：首项取列表顶部留白的另一半（另一半已写进行上外补），尾行按与上一块的间距外补（测量与显示共用，与 Mac `topPadding` 同一函数）
    private func topMargin(for item: ListItem) -> CGFloat {
        switch item {
        case .loadEarlier:
            return DS.TranscriptGap.listTop
        case .row(let rowId):
            return rowSnapshots[rowId]?.isFirst == true ? TranscriptSpacing.splitBottom(DS.TranscriptGap.listTop) : 0
        case .tailThinking, .tailSubagents:
            guard let block = block(for: item, in: rowSnapshots), let index = items.firstIndex(of: item) else { return 0 }
            let previous = index > 0 ? self.block(for: items[index - 1], in: rowSnapshots) : nil
            return TranscriptSpacing.topPadding(after: previous, for: block)
        }
    }

    /// 底部留白：末行尾部留白一半已写进行下外补，这里只补另一半；尾行保留整段列表底部留白
    private func bottomInset(for item: ListItem) -> CGFloat {
        switch item {
        case .row(let rowId):
            guard rowSnapshots[rowId]?.isLast == true else { return 0 }
            let trailing = TranscriptSpacing.listBottomInset(after: block(for: item, in: rowSnapshots))
            return TranscriptSpacing.splitTop(trailing)
        case .tailThinking, .tailSubagents:
            return items.last == item ? TranscriptSpacing.listBottomInset(after: block(for: item, in: rowSnapshots)) : 0
        case .loadEarlier:
            return 0
        }
    }

    private func markdownConfiguration(for item: ListItem) -> TranscriptMarkdownView.Configuration? {
        guard case .row(let rowId) = item, let snap = rowSnapshots[rowId],
              let row = effectiveRow(for: item), case .replyMarkdown(_, let markdown) = row.kind else { return nil }
        return .init(
            markdown: markdown,
            chatFontSize: Self.chatFontSize,
            proactiveBar: row.proactiveBar,
            outerTopPadding: row.topPadding,
            outerBottomPadding: row.bottomPadding,
            homeDirectory: session.remoteFiles.homeDirectory
        )
    }

    /// SwiftUI 托管行的内容（单元格显示与离屏测高共用同一份视图，含所属连接的 remoteFiles 与制品地址解析环境），末项带列表底部留白
    private func hostedContent(for item: ListItem) -> AnyView? {
        let inset = bottomInset(for: item)
        let session = session
        return rowContent(for: item).map {
            AnyView(
                $0.padding(.bottom, inset)
                    .environment(\.remoteFiles, session.remoteFiles)
                    .environment(\.artifactURLResolver, ArtifactURLResolver { reference in
                        session.resolveArtifactHTTPURL(for: reference)
                    })
                    .environment(\.artifactMetaProvider, ArtifactMetaProvider { [session = session] id in
                        session.mirror.artifact(id: id)
                    })
                    .environment(\.artifactServerId, serverId)
            )
        }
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
            guard let snap = rowSnapshots[rowId], let row = effectiveRow(for: item) else { return nil }
            return AnyView(
                ChatRowCell(
                    row: row,
                    senderBot: snap.senderBot,
                    surface: snap.surface,
                    isSurfaceReadOnly: snap.isSurfaceReadOnly,
                    chatFontSize: Self.chatFontSize,
                    isRowExpanded: snap.isRowExpanded,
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
                  let startedAt = model.thinkingStartDate else { return nil }
            return AnyView(
                ChatThinkingTailView(mirror: mirror, bot: bot, threadId: conversationId, startedAt: startedAt)
                    .dynamicTypeSize(dynamicTypeSize)
            )

        case .tailSubagents:
            guard let bot = mirror.target(for: conversationId)?.bot else { return nil }
            let subagents = mirror.subagents(forThread: conversationId)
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
                            accessibilityLabel: SessionTerminalEntry.rex.openTitle,
                            help: SessionTerminalEntry.rex.openTitle
                        ) {
                            session.openInRex(bot, subagentName: subagent.name)
                        }
                    }
                }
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
        point: CGPoint
    ) -> UIContextMenuConfiguration? {
        guard let indexPath = indexPaths.first,
              let source = replyMenuSource(at: indexPath) else { return nil }
        activeMenuIndexPath = indexPath
        let tappedItem = dataSource.itemIdentifier(for: indexPath)
        return UIContextMenuConfiguration(identifier: source.replyId as NSString, previewProvider: nil) { [weak self] _ in
            self?.replyMenu(for: source, preferredItem: tappedItem, locationInCollectionView: point)
        }
    }

    private func replyMenuSource(at indexPath: IndexPath) -> ReplyMenuSource? {
        guard case .row(let rowId) = dataSource.itemIdentifier(for: indexPath),
              let snap = rowSnapshots[rowId],
              let replyId = snap.row.replyMenuId else { return nil }
        return model.replyMenuSources[replyId]
    }

    /// 菜单项顺序固定：拷贝 / 引用 / 选择文本 / 查看过程（无过程或无引用时不显示对应项）
    private func replyMenu(
        for source: ReplyMenuSource,
        preferredItem: ListItem?,
        locationInCollectionView: CGPoint
    ) -> UIMenu {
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
                Task { @MainActor [weak self] in
                    self?.beginTextSelection(
                        replyId: source.replyId,
                        preferredItem: preferredItem,
                        locationInCollectionView: locationInCollectionView
                    )
                }
            })
        }
        if let process = source.process {
            elements.append(.action(title: L("查看过程", "Show process"), icon: .systemImage(ReplyProcessInfo.symbolName)) { [weak self] in
                Task { @MainActor [weak self] in self?.presentProcessDetail(process) }
            })
        }
        return NativeMenuBuilder.uiMenu(MenuModel(
            title: source.date.map(TranscriptTimestamp.contextMenuTitle),
            elements: elements
        ))
    }

    /// 长按预览：亮暗都沿用系统 cell 预览并垫实底色（深色用抬升底色，才能与系统压暗背景区分出高亮块）
    private func targetedPreview(for configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        guard let replyId = configuration.identifier as? String else { return nil }
        let fallback = collectionView.indexPathsForVisibleItems
            .filter { replyMenuSource(at: $0)?.replyId == replyId }
            .sorted()
            .first
        guard let indexPath = activeMenuIndexPath ?? fallback,
              let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        let parameters = UIPreviewParameters()
        parameters.backgroundColor = DS.Surface.menuPreviewBackgroundUIColor
        // 正文行抬起正文块容器（含行上下外补），不把列表首尾留白带进预览卡片
        if let blockView = Self.markdownBlockView(in: cell) {
            return UITargetedPreview(view: blockView, parameters: parameters)
        }
        return UITargetedPreview(view: cell, parameters: parameters)
    }

    /// 菜单「选择文本」：优先定位到长按所在正文行，仅选中手指附近的单个词并交由系统拖动手柄接管（不自动全选）
    private func beginTextSelection(
        replyId: String,
        preferredItem: ListItem?,
        locationInCollectionView: CGPoint
    ) {
        let tappedMarkdownRow: TranscriptDisplayRow? = {
            guard case .row(let rowId) = preferredItem else { return nil }
            return model.displayRows.first {
                $0.id == rowId && $0.kind.replyId == replyId && isReplyMarkdown($0.kind)
            }
        }()
        guard let row = tappedMarkdownRow ?? model.displayRows.first(where: { row in
            row.kind.replyId == replyId && isReplyMarkdown(row.kind)
        }) else { return }
        let matchedTappedRow = tappedMarkdownRow != nil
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
            let pointInMarkdown = matchedTappedRow
                ? self.collectionView.convert(locationInCollectionView, to: markdownView)
                : nil
            markdownView.beginTextSelection(at: pointInMarkdown)
        }
    }

    private func isReplyMarkdown(_ kind: TranscriptDisplayRow.Kind) -> Bool {
        if case .replyMarkdown = kind { return true }
        return false
    }

    /// 正文块容器（正文视图的父视图，含行上下外补、不含列表首尾留白）：长按预览与定位高亮共用
    private static func markdownBlockView(in view: UIView) -> UIView? {
        firstTranscriptMarkdownView(in: view)?.superview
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
            _ = model.thinkingStartDate
            _ = model.latestUserKey
            _ = model.pendingCount
            _ = model.arrivedReplyId
            _ = mirror.bots
            _ = mirror.threads
            _ = mirror.threadStatuses
            _ = mirror.surfaces
            _ = mirror.subagentsByThread
            _ = mirror.isRexInstalled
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

    private func applyDataAndScrollTriggers(
        isInitialLoad: Bool,
        forceReconfigureAll: Bool = false,
        preserveAnchor: VisibleAnchor? = nil
    ) {
        let target = mirror.target(for: conversationId)
        let rows = model.displayRows
        let hiddenCount = model.hiddenCount
        let rowContentChanged = rows != lastDisplayRows
        lastDisplayRows = rows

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
                isRowExpanded: isRowExpanded,
                dynamicTypeSize: dynamicTypeSize
            )
            nextSnapshots[row.id] = snap
            nextItems.append(.row(row.id))
        }

        // 条件尾部行：空闲时不在 snapshot 中，消除 1pt EmptyView 占位
        var tailItemsChanged = false
        if let target {
            let subagents = mirror.subagents(forThread: conversationId)
            let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
            let thinkingStart = model.thinkingStartDate
            if thinkingStart != nil {
                nextItems.append(.tailThinking)
                if forceReconfigureAll || lastTailThinkingStart != thinkingStart {
                    itemsToReconfigure.append(.tailThinking)
                }
            }
            if !subagents.isEmpty {
                nextItems.append(.tailSubagents)
                if forceReconfigureAll || lastSubagentSignature != subagents || lastTailShowsRex != showsRex {
                    itemsToReconfigure.append(.tailSubagents)
                }
            }
            tailItemsChanged = (lastTailThinkingStart != thinkingStart) || (lastSubagentSignature != subagents)
            lastTailThinkingStart = thinkingStart
            lastSubagentSignature = subagents
            lastTailShowsRex = showsRex
            _ = target
        } else {
            lastTailThinkingStart = nil
            lastSubagentSignature = []
        }

        // 末项与尾行相邻关系定下来后再比对：末行要加列表底部留白或与尾行平分间距，尾行的顶部留白取决于上一块
        if let lastRowIndex = nextItems.lastIndex(where: { if case .row = $0 { true } else { false } }),
           case .row(let lastId) = nextItems[lastRowIndex] {
            if lastRowIndex == nextItems.count - 1 {
                nextSnapshots[lastId]?.isLast = true
            } else if let next = block(for: nextItems[lastRowIndex + 1], in: nextSnapshots), next.role == .working {
                nextSnapshots[lastId]?.followingWorkingBlock = next
            }
        }
        for row in rows where forceReconfigureAll || rowSnapshots[row.id] != nextSnapshots[row.id] {
            itemsToReconfigure.append(.row(row.id))
        }
        var nextTailLayouts: [ListItem: TailLayout] = [:]
        for (index, item) in nextItems.enumerated() {
            switch item {
            case .tailThinking, .tailSubagents:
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
        // 列表顺序、行载荷与尾行均无变化时跳过 snapshot apply 与无谓的标识集合构建
        let needsSnapshotApply = nextItems != items
            || !itemsToReconfigure.isEmpty
            || tailItemsChanged
            || forceReconfigureAll
        rowSnapshots = nextSnapshots
        items = nextItems
        syncEmptyState(target: target, isEmpty: nextItems.isEmpty)
        if needsSnapshotApply {
            let previousIds = Set(dataSource.snapshot().itemIdentifiers)
            if forceReconfigureAll { rowHeights.invalidateAll() } else { rowHeights.invalidate(itemsToReconfigure) }
            // 翻看历史或长消息展开/收起时保持视口内容不动
            let anchor = preserveAnchor ?? (wasPinnedToBottom || isInitialLoad ? nil : visibleAnchor())

            var snapshot = NSDiffableDataSourceSnapshot<Section, ListItem>()
            snapshot.appendSections([.main])
            snapshot.appendItems(nextItems, toSection: .main)
            let validReconfigure = itemsToReconfigure.filter { previousIds.contains($0) }
            if !validReconfigure.isEmpty {
                snapshot.reconfigureItems(validReconfigure)
            }
            dataSource.apply(snapshot, animatingDifferences: false)
            // 就地重配的行不会触发布局重算，行高要显式刷新
            if !validReconfigure.isEmpty { collectionView.collectionViewLayout.invalidateLayout() }
            if let anchor { restore(anchor) }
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

        guard scrollDriver.hasAppeared else {
            // push 转场期间（viewDidAppear 之前）后台预编译回填：立即无动画贴底，避免转场停在旧偏移
            if rowContentChanged { scrollDriver.handlePrewarmFinished() }
            return
        }

        if userMessageAdded || pendingIncreased {
            scrollDriver.scrollToBottom(interruptMomentum: false)
        } else if replyArrived, let replyId = newArrivedReplyId {
            let replyRowIds = rows.filter { $0.scrollReplyId == replyId }.map(\.id)
            scrollDriver.handleArrivedReply(replyId, rowIds: replyRowIds)
        } else if preserveAnchor != nil {
            // 展开 / 收起已显式锁定被点行视口锚点，不触发贴底把当前行顶走
        } else if TranscriptContentScrollPolicy.shouldSnapToBottomImmediately(
            wasPinnedToBottom: wasPinnedToBottom,
            rowContentChanged: rowContentChanged
        ) {
            scrollDriver.followBottomAfterContentGrowth(animated: false)
        } else if wasPinnedToBottom && (contextResetAdded || tailItemsChanged || forceReconfigureAll) {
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
                let row = effectiveRow(for: item)
                return .height(
                    topMargin(for: item) + (row?.topPadding ?? 0) + TranscriptMarkdownView.height(for: markdown, width: contentWidth)
                        + (row?.bottomPadding ?? 0) + bottomInset(for: item)
                )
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
        let expandAnchor = pendingExpandAnchor
        pendingExpandAnchor = nil
        let wasPinned = scrollDriver.isPinnedToBottom
        let anchor = expandAnchor ?? (wasPinned ? nil : visibleAnchor())
        collectionView.collectionViewLayout.invalidateLayout()
        collectionView.setNeedsLayout()
        collectionView.layoutIfNeeded()
        if let anchor { restore(anchor) }
        if expandAnchor == nil, wasPinned, scrollDriver.hasAppeared { scrollDriver.followBottomAfterContentGrowth(animated: false) }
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

    private func restore(_ anchor: VisibleAnchor) {
        collectionView.layoutIfNeeded()
        guard let indexPath = dataSource.indexPath(for: anchor.item),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return }
        let targetY = frame.minY + anchor.offsetFromItemTop - collectionView.adjustedContentInset.top
        guard abs(collectionView.contentOffset.y - targetY) > 0.5 else { return }
        collectionView.contentOffset.y = targetY
    }

    private func anchor(for item: ListItem) -> VisibleAnchor? {
        guard let indexPath = dataSource.indexPath(for: item),
              let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { return nil }
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        return VisibleAnchor(item: item, offsetFromItemTop: top - frame.minY)
    }

    private func toggleRowExpanded(_ rowId: String) {
        let targetAnchor = anchor(for: .row(rowId)) ?? visibleAnchor()
        if expandedRowIds.contains(rowId) {
            expandedRowIds.remove(rowId)
        } else {
            expandedRowIds.insert(rowId)
        }
        pendingExpandAnchor = targetAnchor
        applyDataAndScrollTriggers(isInitialLoad: false, preserveAnchor: targetAnchor)
    }

    private func senderBot(for row: TranscriptDisplayRow) -> Bot? {
        switch row.kind {
        case .botPill(let senderId, _, _):
            return mirror.bots.first { $0.id == senderId }
        case .notice(let task):
            return task.senderBotId.flatMap { senderId in mirror.bots.first { $0.id == senderId } }
        default:
            return nil
        }
    }

    isolated deinit {
        isObserving = false
    }
}
