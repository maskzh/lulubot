import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 侧栏表格滚动视图：复用 `ScrollPocketSuppressingScrollView` 隐藏分栏控制器自动注入的系统滚动口袋 / 背景层
typealias SidebarScrollView = ScrollPocketSuppressingScrollView

/// 侧栏列表表格：不画选中、不接管焦点，点击与悬停事件交给单元格内托管的 SwiftUI 行视图；
/// 自行按命中行弹出右键菜单，并绘制贴合行卡片内缩与圆角的强调色高亮框（对齐访达 / 备忘录，替代系统方形右键外框）
final class SidebarTableView: NSTableView {
    /// 右键高亮框叠放层级：高于单元格视图，确保描边不被行底色遮挡
    private static let highlightLayerZPosition: CGFloat = 1000
    /// 右键高亮框描边宽度（与系统焦点 / 选中环一致）
    nonisolated static let contextMenuHighlightLineWidth: CGFloat = DS.Stroke.selectionRing

    override var acceptsFirstResponder: Bool { false }
    /// 最近一次右键 / ⌃ 点击命中的行索引
    private(set) var contextMenuRow: Int = -1
    /// 当前正在展示右键圆角高亮框的行索引（-1 表示未展示）
    private(set) var highlightedContextMenuRow: Int = -1
    /// 当前高亮行顶部不属于行卡片的留白（项目父行的组间留白）
    private var highlightedContextMenuTopInset: CGFloat = 0
    /// 贴合行卡片圆角的右键高亮框图层
    private let contextMenuHighlightLayer = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configureHighlightLayer()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configureHighlightLayer()
    }

    /// 按表格行区域推算贴合卡片内缩与内描边的圆角矩形，扣除行顶部不属于卡片的留白（纯几何计算，便于单测验证）
    nonisolated static func contextMenuHighlightRect(forRowRect rowRect: CGRect, topInset: CGFloat = 0) -> CGRect {
        let inset = SidebarMetrics.listHorizontalPadding
        let halfLine = contextMenuHighlightLineWidth / 2
        var cardRect = rowRect.insetBy(dx: inset, dy: 0)
        cardRect.origin.y += topInset
        cardRect.size.height -= topInset
        return cardRect.insetBy(dx: halfLine, dy: halfLine)
    }

    /// 更新当前展示右键圆角高亮框的行索引（传 -1 隐藏）与该行顶部留白
    func setHighlightedContextMenuRow(_ row: Int, topInset: CGFloat = 0) {
        highlightedContextMenuRow = row
        highlightedContextMenuTopInset = topInset
        updateContextMenuHighlightLayer()
    }

    override func layout() {
        super.layout()
        updateContextMenuHighlightLayer()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateContextMenuHighlightLayer()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let menu else {
            contextMenuRow = -1
            return nil
        }
        contextMenuRow = row
        menu.delegate?.menuNeedsUpdate?(menu)
        guard !menu.items.isEmpty else {
            contextMenuRow = -1
            return nil
        }
        return menu
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let menu = menu(for: event) else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func mouseDown(with event: NSEvent) {
        guard event.modifierFlags.contains(.control), let menu = menu(for: event) else {
            super.mouseDown(with: event)
            return
        }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    private func configureHighlightLayer() {
        wantsLayer = true
        contextMenuHighlightLayer.fillColor = nil
        contextMenuHighlightLayer.lineWidth = Self.contextMenuHighlightLineWidth
        contextMenuHighlightLayer.zPosition = Self.highlightLayerZPosition
        contextMenuHighlightLayer.isHidden = true
        layer?.addSublayer(contextMenuHighlightLayer)
    }

    private func updateContextMenuHighlightLayer() {
        if contextMenuHighlightLayer.superlayer == nil {
            wantsLayer = true
            layer?.addSublayer(contextMenuHighlightLayer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        guard highlightedContextMenuRow >= 0, highlightedContextMenuRow < numberOfRows else {
            contextMenuHighlightLayer.isHidden = true
            contextMenuHighlightLayer.path = nil
            return
        }
        let strokeRect = Self.contextMenuHighlightRect(forRowRect: rect(ofRow: highlightedContextMenuRow), topInset: highlightedContextMenuTopInset)
        guard strokeRect.width > 0, strokeRect.height > 0 else {
            contextMenuHighlightLayer.isHidden = true
            return
        }
        let radius = max(0, SidebarMetrics.rowCornerRadius - Self.contextMenuHighlightLineWidth / 2)
        contextMenuHighlightLayer.frame = bounds
        contextMenuHighlightLayer.path = CGPath(
            roundedRect: strokeRect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        var strokeColor = NSColor.controlAccentColor.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            strokeColor = (NSColor.controlAccentColor.usingColorSpace(.sRGB) ?? NSColor.controlAccentColor).cgColor
        }
        contextMenuHighlightLayer.strokeColor = strokeColor
        contextMenuHighlightLayer.isHidden = false
    }
}

/// 托管单行 SwiftUI 响应式视图的单元格：左右留出侧栏列表水平外边距
final class SidebarTableCellView: NSTableCellView {
    /// 复用标识
    static let identifier = NSUserInterfaceItemIdentifier("sidebar-row")
    /// 轻量响应式行宿主
    let host = NSHostingView(rootView: AnyView(EmptyView()))

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        host.sizingOptions = []
        addSubview(host)
    }

    required init?(coder _: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let inset = SidebarMetrics.listHorizontalPadding
        host.frame = NSRect(
            x: inset,
            y: 0,
            width: max(0, bounds.width - inset * 2),
            height: bounds.height
        )
    }
}

/// 侧栏统一表格容器控制器（主窗口三份列表与项目独立窗口单项目会话列表共用）：
/// - 只观察行序列结构，同模式内走 NSTableView 增量更新（项目会话增删带原生列表动画），跨模式 / 首帧整表重载
/// - 单元格各自托管轻量响应式 SwiftUI 行视图，内容变化只重绘对应行
/// - 行高按行种类缓存实测固定高度，滚动过程不动态测量
/// - 唯一原生右键菜单按点击行动态填充，弹窗状态托管在宿主视图
@MainActor
final class SidebarTableController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let state: AppState
    private let actions: ChatWindowActions?
    private let dialogs: SidebarDialogsModel
    private let treeState: SidebarTreeStateModel?
    private let projectWindowState: ProjectWindowState?
    private let onRequestDeleteBot: ((Bot, ConversationRef, MacConnection) -> Void)?

    /// 列表视为「停在顶部附近」的最大文档位移：搜索框展开 / 收起时回到新的顶部留白
    static let nearTopTolerance: CGFloat = DS.Spacing.xxl

    /// 侧栏表格滚动区内容内边距：顶部为悬浮控件高度 + 列表顶部留白（随搜索框显隐变化），底部留少量呼吸间隙
    static func scrollContentInsets(showsSearch: Bool) -> NSEdgeInsets {
        contentInsets(top: SidebarMetrics.listContentTopInset(showsSearch: showsSearch))
    }

    /// 实际生效的顶部内边距：首行为项目父行时扣除其组间留白，列表顶部与对话列表同高
    static func effectiveTopInset(base: CGFloat, firstRow: SidebarRow?) -> CGFloat {
        base - (firstRow?.contentTopInset ?? 0)
    }

    /// 按顶部内边距构造滚动区内容内边距
    private static func contentInsets(top: CGFloat) -> NSEdgeInsets {
        NSEdgeInsets(top: top, left: 0, bottom: DS.Spacing.sm, right: 0)
    }

    /// 顶部内边距变化后应保持的 clipView 原点：原本停在顶部附近时紧贴新留白，否则保持当前可见文档位移
    static func clipOriginPreservingTop(origin: CGPoint, previousTopInset: CGFloat, newTopInset: CGFloat) -> CGPoint {
        let documentOffset = origin.y + previousTopInset
        if documentOffset <= nearTopTolerance {
            return CGPoint(x: origin.x, y: -newTopInset)
        }
        return CGPoint(x: origin.x, y: origin.y + previousTopInset - newTopInset)
    }

    let scrollView = SidebarScrollView()
    let tableView = SidebarTableView()
    private let tableMenu = SidebarTableMenu()

    /// 当前列表模式
    private(set) var mode: SidebarListMode
    /// 当前表格行序列
    private(set) var rows: [SidebarRow] = []
    /// 是否处于结构观察中
    private var isObserving = false
    /// 观察代次：模式切换后旧回调直接忽略
    private var observationGeneration: UInt64 = 0
    /// 是否已有排队中的结构刷新
    private var hasScheduledRefresh = false
    /// 项目独立窗口上次应用行序列时快照是否已就绪（避免首份快照到达时整批播插入动画）
    private var hadLoadedProjectWindowSnapshot = false
    /// 当前滚动区顶部内容内边距（随搜索框展开 / 收起或项目独立窗口顶边距动态更新）
    private(set) var topContentInset: CGFloat

    init(
        state: AppState,
        actions: ChatWindowActions? = nil,
        dialogs: SidebarDialogsModel,
        treeState: SidebarTreeStateModel? = nil,
        projectWindowState: ProjectWindowState? = nil,
        initialMode: SidebarListMode = .conversations,
        topContentInset: CGFloat = SidebarMetrics.listContentTopInset(showsSearch: false),
        onRequestDeleteBot: ((Bot, ConversationRef, MacConnection) -> Void)? = nil
    ) {
        self.state = state
        self.actions = actions
        self.dialogs = dialogs
        self.treeState = treeState
        self.projectWindowState = projectWindowState
        self.mode = initialMode
        self.topContentInset = topContentInset
        self.onRequestDeleteBot = onRequestDeleteBot
        super.init(nibName: nil, bundle: nil)
        configureTableView()
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = Self.contentInsets(top: effectiveTopContentInset)
        root.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableMenu.clickedRowProvider = { [weak self] in self?.tableView.contextMenuRow ?? -1 }
        tableMenu.onHighlightRowChange = { [weak self] row in
            guard let self else { return }
            let topInset = self.rows.indices.contains(row) ? self.rows[row].contentTopInset : 0
            self.tableView.setHighlightedContextMenuRow(row, topInset: topInset)
        }
        tableMenu.modelProvider = { [weak self] row in
            guard let self else { return nil }
            let state = self.state
            let dialogs = self.dialogs
            let actions = self.actions
            let requestDelete = self.onRequestDeleteBot
            let isProjectWindow = self.projectWindowState != nil
            return SidebarRowMenuBuilder.model(
                for: row,
                state: state,
                dialogs: dialogs,
                isProjectWindow: isProjectWindow,
                onOpenWindow: { actions?.onOpenWindow?($0) },
                onRequestDelete: { bot, ref, connection in requestDelete?(bot, ref, connection) },
                onOpenProjectWindow: { home, ref in actions?.onOpenProjectWindow?(home, ref) },
                onFocusProjectInMainWindow: actions?.onFocusProjectInMainWindow.map { focus in
                    { home, ref in focus(home, ref) }
                }
            )
        }
        tableView.menu = tableMenu.menu
        startObserving(forceReload: true)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let width = scrollView.contentView.bounds.width
        if width > 0, abs(tableView.frame.width - width) > 0.5 {
            tableView.setFrameSize(NSSize(width: width, height: tableView.frame.height))
            if let column = tableView.tableColumns.first, abs(column.width - width) > 0.5 {
                column.width = width
            }
        }
    }

    /// 外部模式变化（对话 / 项目 / 搜索切换）：跨模式整表重载并重建结构观察
    func update(mode newMode: SidebarListMode) {
        guard mode != newMode else { return }
        mode = newMode
        guard isViewLoaded else { return }
        startObserving(forceReload: true)
    }

    /// 外部搜索框显隐变化：同步更新滚动区顶部内边距并保持首行位置
    func update(showsSearch: Bool) {
        updateTopContentInset(SidebarMetrics.listContentTopInset(showsSearch: showsSearch))
    }

    /// 当前实际生效的顶部内边距（随首行种类变化）
    private var effectiveTopContentInset: CGFloat {
        Self.effectiveTopInset(base: topContentInset, firstRow: rows.first)
    }

    /// 动态更新顶部内容内边距：列表停在顶部附近时紧贴新留白，其余情况保持当前可见文档位移
    func updateTopContentInset(_ newTop: CGFloat) {
        let previousTop = effectiveTopContentInset
        topContentInset = newTop
        applyEffectiveTopContentInset(previousTop: previousTop)
    }

    /// 生效顶部内边距变化时更新滚动区（搜索框显隐、首行种类变化共用）
    private func applyEffectiveTopContentInset(previousTop: CGFloat) {
        let newTop = effectiveTopContentInset
        guard abs(previousTop - newTop) > 0.5, isViewLoaded else { return }
        let clipView = scrollView.contentView
        let newOrigin = Self.clipOriginPreservingTop(
            origin: clipView.bounds.origin,
            previousTopInset: previousTop,
            newTopInset: newTop
        )
        scrollView.contentInsets = Self.contentInsets(top: newTop)
        clipView.scroll(to: newOrigin)
        scrollView.reflectScrolledClipView(clipView)
    }

    // MARK: - 表格配置

    private func configureTableView() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar-main"))
        column.resizingMask = .autoresizingMask
        column.maxWidth = .greatestFiniteMagnitude
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.intercellSpacing = NSSize(width: 0, height: SidebarMetrics.rowSpacing)
        tableView.gridStyleMask = []
        tableView.usesAutomaticRowHeights = false
        tableView.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        tableView.autoresizingMask = [.width]
        tableView.dataSource = self
        tableView.delegate = self
    }

    // MARK: - 行序列观察与增量更新

    /// 启动结构观察：只在闭包内读取决定行序列与顺序的结构状态，内容变化不触发整表 diff
    private func startObserving(forceReload: Bool) {
        isObserving = true
        observationGeneration &+= 1
        hasScheduledRefresh = false
        let generation = observationGeneration
        let newRows = withObservationTracking {
            computeRows()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.scheduleRefresh()
            }
        }
        apply(rows: newRows, reload: forceReload)
    }

    /// 合并同一轮事件中的多次结构变化，下一轮主线程任务重算行序列
    private func scheduleRefresh() {
        guard isObserving, !hasScheduledRefresh else { return }
        hasScheduledRefresh = true
        let generation = observationGeneration
        Task { @MainActor [weak self] in
            guard let self, self.isObserving, self.observationGeneration == generation else { return }
            self.hasScheduledRefresh = false
            self.observeRows()
        }
    }

    /// 重算行序列并重新登记观察
    private func observeRows() {
        observationGeneration &+= 1
        let generation = observationGeneration
        let newRows = withObservationTracking {
            computeRows()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObserving, self.observationGeneration == generation else { return }
                self.scheduleRefresh()
            }
        }
        apply(rows: newRows, reload: false)
    }

    /// 计算当前模式下的行序列（仅访问结构状态）
    private func computeRows() -> [SidebarRow] {
        switch mode {
        case .conversations:
            return SidebarRowBuilder.conversationRows(refs: state.filteredConversationItems.map(\.ref))
        case .projects:
            let treeState = self.treeState
            let active = state.filteredActiveProjectItems.map { projectItem -> SidebarProjectBuildItem in
                let home = ProjectHomeRef(serverId: projectItem.connection.id, projectId: projectItem.project.id)
                let threadIds: [String] = state.isProjectExpanded(home)
                    ? projectItem.connection.session.mirror.projectWindowRows(projectId: projectItem.project.id).map(\.id)
                    : []
                return SidebarProjectBuildItem(home: home, threadIds: threadIds)
            }
            let archived = state.filteredArchivedProjectItems.map { projectItem -> SidebarProjectBuildItem in
                let home = ProjectHomeRef(serverId: projectItem.connection.id, projectId: projectItem.project.id)
                let isExpanded = (treeState?.showsArchived ?? false) && state.isProjectExpanded(home)
                let threadIds: [String] = isExpanded
                    ? projectItem.connection.session.mirror.projectWindowRows(projectId: projectItem.project.id).map(\.id)
                    : []
                return SidebarProjectBuildItem(home: home, threadIds: threadIds)
            }
            return SidebarRowBuilder.projectRows(
                active: active,
                archived: archived,
                collapsedActiveKeys: Set(active.map(\.home).filter { !state.isProjectExpanded($0) }.map(\.compositeKey)),
                showsArchived: treeState?.showsArchived ?? false,
                expandedArchivedKeys: Set(archived.map(\.home).filter { state.isProjectExpanded($0) }.map(\.compositeKey))
            )
        case .projectWindow(let home):
            guard let connection = state.pool.connection(for: home.serverId),
                  connection.session.mirror.project(id: home.projectId) != nil else { return [] }
            let threadIds = connection.session.mirror.projectWindowRows(projectId: home.projectId).map(\.id)
            return SidebarRowBuilder.projectWindowRows(home: home, threadIds: threadIds)
        case .search:
            let search = state.homeSearch
            let projects = search.matchedProjects.map {
                ProjectHomeRef(serverId: $0.connection.id, projectId: $0.project.id)
            }
            let artifacts = search.matchedArtifacts.map {
                SidebarArtifactRef(serverId: $0.serverId, id: $0.id)
            }
            let groups = search.messageGroups.map {
                SidebarSearchBuildInput.MessageGroup(ref: $0.ref, hitIds: $0.hits.map(\.id))
            }
            return SidebarRowBuilder.searchRows(SidebarSearchBuildInput(
                projects: projects,
                artifacts: artifacts,
                messageGroups: groups,
                isAwaiting: search.isAwaitingMessageResults
            ))
        }
    }

    /// 项目独立窗口当前所属连接的快照是否已加载完成
    private func isProjectWindowSnapshotLoaded() -> Bool {
        guard case .projectWindow(let home) = mode else { return false }
        return state.pool.connection(for: home.serverId)?.session.mirror.hasLoadedSnapshot ?? false
    }

    /// 应用新行序列：跨模式 / 首帧整表重载，同模式增量更新并按策略播放标准列表动画
    private func apply(rows newRows: [SidebarRow], reload: Bool) {
        let previousTop = effectiveTopContentInset
        defer { applyEffectiveTopContentInset(previousTop: previousTop) }
        let wasSnapshotLoaded = hadLoadedProjectWindowSnapshot
        hadLoadedProjectWindowSnapshot = isProjectWindowSnapshotLoaded()
        tableMenu.rows = newRows
        if reload {
            rows = newRows
            tableView.reloadData()
            return
        }
        let oldRows = rows
        let allowsEmptyTransition = mode.isProjectWindow && wasSnapshotLoaded
        let plan = SidebarRowDiff.plan(
            from: oldRows,
            to: newRows,
            crossMode: false,
            allowsEmptyTransition: allowsEmptyTransition
        )
        guard !plan.isEmpty else { return }
        rows = newRows
        if plan.reloads {
            tableView.reloadData()
            return
        }
        let animation = SidebarRowAnimationPolicy.animation(
            mode: mode,
            old: oldRows,
            new: newRows,
            diff: plan.diff,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        )
        Self.performUpdates(on: tableView, diff: plan.diff, animation: animation)
    }

    /// 在 `NSTableView` 上执行增量增删与重排动画
    static func performUpdates(
        on tableView: NSTableView,
        diff: SidebarRowDiffPlan,
        animation: SidebarTableAnimation
    ) {
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = animation.duration
        // NSTableView 内部用显式动画驱动行增删与重排；开启隐式动画会让动画容器与复用行从表格顶部飘下
        NSAnimationContext.current.allowsImplicitAnimation = false
        if animation.isAnimated {
            NSAnimationContext.current.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        }
        tableView.beginUpdates()
        if !diff.removals.isEmpty {
            tableView.removeRows(at: diff.removals, withAnimation: animation.removal)
        }
        for move in diff.moves {
            tableView.moveRow(at: move.from, to: move.to)
        }
        if !diff.insertions.isEmpty {
            tableView.insertRows(at: diff.insertions, withAnimation: animation.insertion)
        }
        tableView.endUpdates()
        NSAnimationContext.endGrouping()
    }

    // MARK: - NSTableView

    func numberOfRows(in _: NSTableView) -> Int { rows.count }

    func tableView(_: NSTableView, heightOfRow row: Int) -> CGFloat {
        SidebarRowHeights.height(for: rows[row])
    }

    func tableView(_: NSTableView, shouldSelectRow _: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
        let cell = tableView.makeView(withIdentifier: SidebarTableCellView.identifier, owner: nil) as? SidebarTableCellView
            ?? SidebarTableCellView()
        cell.host.rootView = hostedRootView(for: rows[row])
        return cell
    }

    /// 单元格托管的响应式行视图：只传 state 与行引用，内容由行视图自行订阅
    private func hostedRootView(for row: SidebarRow) -> AnyView {
        let content: AnyView
        switch row {
        case .conversation(let ref):
            let openWindow = actions?.onOpenWindow
            content = AnyView(SidebarConversationCell(state: state, ref: ref, onOpenWindow: { openWindow?($0) }))
        case .project(let home), .archivedProject(let home):
            content = AnyView(projectCell(for: home))
        case .projectThread(let home, let threadId):
            content = AnyView(SidebarProjectThreadCell(
                state: state,
                home: home,
                threadId: threadId,
                projectWindowState: projectWindowState
            ))
        case .projectEmpty:
            content = AnyView(SidebarProjectEmptyRow())
        case .archivedHeader:
            if let treeState {
                content = AnyView(SidebarArchivedHeaderCell(state: state, treeState: treeState))
            } else {
                content = AnyView(EmptyView())
            }
        case .searchProjectsHeader:
            content = AnyView(SidebarSearchSectionHeaderCell(state: state, kind: .projects))
        case .searchProject(let home):
            content = AnyView(SidebarSearchProjectCell(state: state, home: home))
        case .searchArtifactsHeader:
            content = AnyView(SidebarSearchSectionHeaderCell(state: state, kind: .artifacts))
        case .searchArtifact(let serverId, let id):
            content = AnyView(SidebarSearchArtifactCell(state: state, serverId: serverId, artifactId: id))
        case .searchMessageGroup(let ref):
            content = AnyView(SidebarSearchMessageGroupCell(state: state, ref: ref))
        case .searchMessageHit(let ref, let hitId):
            content = AnyView(SidebarSearchMessageHitCell(state: state, ref: ref, hitId: hitId))
        case .searchLoading:
            content = AnyView(SidebarSearchLoadingCell())
        }
        return AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
    }

    /// 项目父行单元格：弹窗动作由表格/宿主提供，单元格自身不持有弹窗状态
    private func projectCell(for home: ProjectHomeRef) -> some View {
        let dialogs = self.dialogs
        return SidebarProjectCell(
            state: state,
            home: home,
            onShowInfo: { dialogs.projectInfoHome = home }
        )
    }
}

/// SwiftUI 宿主：把统一侧栏表格接入主窗口侧栏与项目独立窗口侧栏
struct SidebarTableHost: NSViewControllerRepresentable {
    let state: AppState
    let actions: ChatWindowActions?
    let dialogs: SidebarDialogsModel
    let treeState: SidebarTreeStateModel?
    let projectWindowState: ProjectWindowState?
    let mode: SidebarListMode
    /// 顶部搜索框显隐（非 nil 时用于主窗口侧栏动态计算顶部悬浮控件留白；nil 时直接使用固定 `topContentInset`）
    let showsSearch: Bool?
    let fixedTopContentInset: CGFloat
    let onRequestDeleteBot: ((Bot, ConversationRef, MacConnection) -> Void)?

    /// 主窗口侧栏构造入口
    init(
        state: AppState,
        actions: ChatWindowActions,
        dialogs: SidebarDialogsModel,
        treeState: SidebarTreeStateModel,
        mode: SidebarListMode,
        showsSearch: Bool,
        onRequestDeleteBot: @escaping (Bot, ConversationRef, MacConnection) -> Void
    ) {
        self.state = state
        self.actions = actions
        self.dialogs = dialogs
        self.treeState = treeState
        self.projectWindowState = nil
        self.mode = mode
        self.showsSearch = showsSearch
        self.fixedTopContentInset = SidebarMetrics.listContentTopInset(showsSearch: showsSearch)
        self.onRequestDeleteBot = onRequestDeleteBot
    }

    /// 项目独立窗口侧栏构造入口：复用同一原生表格、行高、右键菜单与增删动画
    init(
        state: AppState,
        projectWindowState: ProjectWindowState,
        actions: ChatWindowActions? = nil,
        dialogs: SidebarDialogsModel
    ) {
        self.state = state
        self.actions = actions
        self.dialogs = dialogs
        self.treeState = nil
        self.projectWindowState = projectWindowState
        self.mode = .projectWindow(projectWindowState.projectRef)
        self.showsSearch = nil
        self.fixedTopContentInset = DS.Spacing.sm
        self.onRequestDeleteBot = nil
    }

    func makeNSViewController(context _: Context) -> SidebarTableController {
        let initialTop = showsSearch.map { SidebarMetrics.listContentTopInset(showsSearch: $0) } ?? fixedTopContentInset
        return SidebarTableController(
            state: state,
            actions: actions,
            dialogs: dialogs,
            treeState: treeState,
            projectWindowState: projectWindowState,
            initialMode: mode,
            topContentInset: initialTop,
            onRequestDeleteBot: onRequestDeleteBot
        )
    }

    func updateNSViewController(_ controller: SidebarTableController, context _: Context) {
        controller.update(mode: mode)
        if let showsSearch {
            controller.update(showsSearch: showsSearch)
        } else {
            controller.updateTopContentInset(fixedTopContentInset)
        }
    }
}

/// 侧栏列表容器：统一表格 + 空态 / 搜索等待遮罩（搜索词驱动消息搜索任务）
struct SidebarTableContainer: View {
    let state: AppState
    let actions: ChatWindowActions
    let dialogs: SidebarDialogsModel
    let treeState: SidebarTreeStateModel
    let mode: SidebarListMode
    /// 顶部搜索框是否展开：透传表格控制器动态调整顶部留白
    let showsSearch: Bool
    let onRequestDeleteBot: (Bot, ConversationRef, MacConnection) -> Void

    var body: some View {
        SidebarTableHost(
            state: state,
            actions: actions,
            dialogs: dialogs,
            treeState: treeState,
            mode: mode,
            showsSearch: showsSearch,
            onRequestDeleteBot: onRequestDeleteBot
        )
        .overlay(alignment: .top) {
            SidebarListEmptyOverlay(state: state, mode: mode)
        }
        .overlay {
            if mode == .search {
                SidebarSearchOverlay(state: state)
            }
        }
    }
}
