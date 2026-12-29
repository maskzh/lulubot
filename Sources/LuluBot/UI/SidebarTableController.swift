import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 侧栏表格滚动视图：隐藏分栏控制器自动注入的系统滚动口袋 / 背景层（与 `TranscriptScrollView` 一致）
final class SidebarScrollView: NSScrollView {
    /// 系统自动注入的滚动边缘效果视图类名
    private static let systemEdgeEffectViewNames: Set<String> = ["NSScrollPocket", "BackdropView"]

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        suppressSystemEdgeEffect(in: subview)
    }

    override func layout() {
        super.layout()
        subviews.forEach(suppressSystemEdgeEffect)
    }

    /// 侧栏已自绘边缘渐隐层，隐藏系统滚动口袋避免双层叠加或硬边
    private func suppressSystemEdgeEffect(in subview: NSView) {
        guard Self.systemEdgeEffectViewNames.contains(String(describing: type(of: subview))) else { return }
        subview.isHidden = true
    }
}

/// 侧栏列表表格：不画选中、不接管焦点，点击与悬停事件交给单元格内托管的 SwiftUI 行视图
final class SidebarTableView: NSTableView {
    override var acceptsFirstResponder: Bool { false }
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

/// 侧栏统一表格容器控制器（一个容器，三份数据）：
/// - 只观察行序列结构，同模式内走 NSTableView 增量更新，跨模式 / 清空时整表重载
/// - 单元格各自托管轻量响应式 SwiftUI 行视图，内容变化只重绘对应行
/// - 行高按行种类缓存实测固定高度，滚动过程不动态测量
/// - 唯一原生右键菜单按点击行动态填充，弹窗状态托管在宿主视图
@MainActor
final class SidebarTableController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let state: AppState
    private let actions: ChatWindowActions
    private let dialogs: SidebarDialogsModel
    private let treeState: SidebarTreeStateModel
    private let onRequestDeleteBot: (Bot, ConversationRef, MacConnection) -> Void

    let scrollView = SidebarScrollView()
    let tableView = SidebarTableView()
    private let tableMenu = SidebarTableMenu()
    /// 顶部边缘柔化：以侧栏不透明底色融底
    private let topFade = EdgeFadeView(
        edge: .top,
        edgeInset: 0,
        feather: SidebarMetrics.edgeFadeHeight,
        color: { DS.Surface.sidebarBackgroundNSColor }
    )
    /// 底部边缘柔化：以侧栏不透明底色融底
    private let bottomFade = EdgeFadeView(
        edge: .bottom,
        edgeInset: 0,
        feather: SidebarMetrics.edgeFadeHeight,
        color: { DS.Surface.sidebarBackgroundNSColor }
    )

    /// 当前列表模式
    private(set) var mode: SidebarListMode = .conversations
    /// 当前表格行序列
    private(set) var rows: [SidebarRow] = []
    /// 是否处于结构观察中
    private var isObserving = false
    /// 观察代次：模式切换后旧回调直接忽略
    private var observationGeneration: UInt64 = 0
    /// 是否已有排队中的结构刷新
    private var hasScheduledRefresh = false

    init(
        state: AppState,
        actions: ChatWindowActions,
        dialogs: SidebarDialogsModel,
        treeState: SidebarTreeStateModel,
        onRequestDeleteBot: @escaping (Bot, ConversationRef, MacConnection) -> Void
    ) {
        self.state = state
        self.actions = actions
        self.dialogs = dialogs
        self.treeState = treeState
        self.onRequestDeleteBot = onRequestDeleteBot
        super.init(nibName: nil, bundle: nil)
        configureTableView()
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        let root = NSView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = tableView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: DS.Spacing.sm, left: 0, bottom: DS.Spacing.sm, right: 0)
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        root.addSubview(scrollView)
        topFade.translatesAutoresizingMaskIntoConstraints = false
        bottomFade.translatesAutoresizingMaskIntoConstraints = false
        topFade.alphaValue = 0
        bottomFade.alphaValue = 0
        root.addSubview(topFade)
        root.addSubview(bottomFade)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            topFade.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            topFade.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            topFade.topAnchor.constraint(equalTo: root.topAnchor),
            topFade.heightAnchor.constraint(equalToConstant: SidebarMetrics.edgeFadeHeight),
            bottomFade.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bottomFade.heightAnchor.constraint(equalToConstant: SidebarMetrics.edgeFadeHeight),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableMenu.clickedRowProvider = { [weak self] in self?.tableView.clickedRow ?? -1 }
        tableMenu.modelProvider = { [weak self] row in
            guard let self else { return nil }
            let state = self.state
            let dialogs = self.dialogs
            let actions = self.actions
            let requestDelete = self.onRequestDeleteBot
            return SidebarRowMenuBuilder.model(
                for: row,
                state: state,
                dialogs: dialogs,
                onOpenWindow: { actions.onOpenWindow?($0) },
                onRequestDelete: requestDelete,
                onOpenProjectWindow: { actions.onOpenProjectWindow?($0, nil) }
            )
        }
        tableView.menu = tableMenu.menu
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollGeometryDidChange),
            name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollGeometryDidChange),
            name: NSView.frameDidChangeNotification,
            object: scrollView.contentView
        )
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
        updateEdgeFadeVisibility()
    }

    @objc private func scrollGeometryDidChange() {
        updateEdgeFadeVisibility()
    }

    /// 仅在顶部 / 底部确实有内容滚出可视区时显示柔化渐隐，避免静止在顶 / 底时压暗首尾行
    private func updateEdgeFadeVisibility() {
        let clip = scrollView.contentView
        let topLimit = -scrollView.contentInsets.top
        let showsTop = clip.bounds.origin.y > topLimit + 1
        let docHeight = tableView.frame.height
        let visibleBottom = clip.bounds.maxY - scrollView.contentInsets.bottom
        let showsBottom = docHeight > visibleBottom + 1
        let nextTop: CGFloat = showsTop ? 1 : 0
        let nextBottom: CGFloat = showsBottom ? 1 : 0
        if topFade.alphaValue != nextTop { topFade.alphaValue = nextTop }
        if bottomFade.alphaValue != nextBottom { bottomFade.alphaValue = nextBottom }
    }

    /// 外部模式变化（对话 / 项目 / 搜索切换）：跨模式整表重载并重建结构观察
    func update(mode newMode: SidebarListMode) {
        guard mode != newMode else { return }
        mode = newMode
        guard isViewLoaded else { return }
        startObserving(forceReload: true)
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
            let active = state.filteredActiveProjectItems.map { projectItem -> SidebarProjectBuildItem in
                let home = ProjectHomeRef(serverId: projectItem.connection.id, projectId: projectItem.project.id)
                let threadIds: [String] = state.isProjectExpanded(home)
                    ? projectItem.connection.session.mirror.projectWindowRows(projectId: projectItem.project.id).map(\.id)
                    : []
                return SidebarProjectBuildItem(home: home, threadIds: threadIds)
            }
            let archived = state.filteredArchivedProjectItems.map { projectItem -> SidebarProjectBuildItem in
                let home = ProjectHomeRef(serverId: projectItem.connection.id, projectId: projectItem.project.id)
                let isExpanded = treeState.showsArchived && treeState.expandedArchivedKeys.contains(home.compositeKey)
                let threadIds: [String] = isExpanded
                    ? projectItem.connection.session.mirror.projectWindowRows(projectId: projectItem.project.id).map(\.id)
                    : []
                return SidebarProjectBuildItem(home: home, threadIds: threadIds)
            }
            return SidebarRowBuilder.projectRows(
                active: active,
                archived: archived,
                collapsedActiveKeys: state.collapsedProjectKeys,
                showsArchived: treeState.showsArchived,
                expandedArchivedKeys: treeState.expandedArchivedKeys
            )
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

    /// 应用新行序列：跨模式 / 清空整表重载，同模式增量更新
    private func apply(rows newRows: [SidebarRow], reload: Bool) {
        tableMenu.rows = newRows
        if reload {
            rows = newRows
            tableView.reloadData()
            updateEdgeFadeVisibility()
            return
        }
        let plan = SidebarRowDiff.plan(from: rows, to: newRows, crossMode: false)
        guard !plan.isEmpty else { return }
        rows = newRows
        if plan.reloads {
            tableView.reloadData()
            updateEdgeFadeVisibility()
            return
        }
        NSAnimationContext.beginGrouping()
        NSAnimationContext.current.duration = 0
        tableView.beginUpdates()
        if !plan.diff.removals.isEmpty {
            tableView.removeRows(at: plan.diff.removals, withAnimation: [])
        }
        for move in plan.diff.moves {
            tableView.moveRow(at: move.from, to: move.to)
        }
        if !plan.diff.insertions.isEmpty {
            tableView.insertRows(at: plan.diff.insertions, withAnimation: [])
        }
        tableView.endUpdates()
        NSAnimationContext.endGrouping()
        updateEdgeFadeVisibility()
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
            let openWindow = actions.onOpenWindow
            content = AnyView(SidebarConversationCell(state: state, ref: ref, onOpenWindow: { openWindow?($0) }))
        case .project(let home):
            content = AnyView(projectCell(for: home, isArchived: false))
        case .archivedProject(let home):
            content = AnyView(projectCell(for: home, isArchived: true))
        case .projectThread(let home, let threadId):
            content = AnyView(SidebarProjectThreadCell(state: state, home: home, threadId: threadId))
        case .projectEmpty:
            content = AnyView(SidebarProjectEmptyRow())
        case .archivedHeader:
            content = AnyView(SidebarArchivedHeaderCell(state: state, treeState: treeState))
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

    /// 项目父行单元格：弹窗与窗口动作由表格/宿主提供，单元格自身不持有弹窗状态
    private func projectCell(for home: ProjectHomeRef, isArchived: Bool) -> some View {
        let dialogs = self.dialogs
        let openProjectWindow = actions.onOpenProjectWindow
        return SidebarProjectCell(
            state: state,
            home: home,
            isArchived: isArchived,
            treeState: treeState,
            onOpenWindow: { openProjectWindow?(home, nil) },
            onShowInfo: { dialogs.projectInfoHome = home }
        )
    }
}

/// SwiftUI 宿主：把统一侧栏表格接入 `MacSidebarPane` 中部区域
struct SidebarTableHost: NSViewControllerRepresentable {
    let state: AppState
    let actions: ChatWindowActions
    let dialogs: SidebarDialogsModel
    let treeState: SidebarTreeStateModel
    let mode: SidebarListMode
    let onRequestDeleteBot: (Bot, ConversationRef, MacConnection) -> Void

    func makeNSViewController(context _: Context) -> SidebarTableController {
        SidebarTableController(
            state: state,
            actions: actions,
            dialogs: dialogs,
            treeState: treeState,
            onRequestDeleteBot: onRequestDeleteBot
        )
    }

    func updateNSViewController(_ controller: SidebarTableController, context _: Context) {
        controller.update(mode: mode)
    }
}

/// 侧栏列表容器：统一表格 + 空态 / 搜索等待遮罩（搜索词驱动消息搜索任务）
struct SidebarTableContainer: View {
    let state: AppState
    let actions: ChatWindowActions
    let dialogs: SidebarDialogsModel
    let treeState: SidebarTreeStateModel
    let mode: SidebarListMode
    let onRequestDeleteBot: (Bot, ConversationRef, MacConnection) -> Void

    var body: some View {
        SidebarTableHost(
            state: state,
            actions: actions,
            dialogs: dialogs,
            treeState: treeState,
            mode: mode,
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
