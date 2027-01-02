import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 主窗口左侧原生两栏侧栏：顶部三段入口 + 上下文新建 + 全局搜索，中部按入口切换列表 / 筛选 / 搜索结果，底部服务器状态与工具
struct MacSidebarPane: View {
    @Bindable var state: AppState
    let actions: ChatWindowActions

    @State private var pendingDeleteBot: SidebarPendingBotDelete?
    @State private var newMenuAnchor = NativeMenuAnchorBox()
    @State private var moreMenuAnchor = NativeMenuAnchorBox()
    /// 正在新建项目的服务器连接（驱动新建项目 sheet）
    @State private var newProjectConnection: MacConnection?
    /// 表格行弹窗状态宿主：托管在父视图，避免滚动复用表格 cell 时丢状态
    @State private var sidebarDialogs = SidebarDialogsModel()
    /// 项目树折叠状态宿主（已归档分区与项目展开）
    @State private var sidebarTreeState = SidebarTreeStateModel()
    /// 搜索框按需展开 / 收起状态机
    @State private var searchPresentation = SidebarSearchPresentation()
    /// 快捷键唤起新建菜单前等待入口切换完成、锚点挂载的延迟
    private static let shortcutMenuPresentationDelay: Duration = .milliseconds(50)

    private struct SidebarPendingBotDelete: Identifiable {
        let bot: Bot
        let ref: ConversationRef
        let connection: MacConnection
        var id: String { ref.compositeKey }
    }

    private var installedAgents: [ExternalAgent] {
        state.agents.filter(state.isAgentInstalled)
    }

    var body: some View {
        let _ = state.clientPreferences.language
        // 建立对宿主弹窗状态的观察依赖，单元格/表格设置弹窗状态后本视图即时响应
        let _ = sidebarDialogs.projectInfoHome
        let _ = sidebarDialogs.pendingRenameThread
        let _ = sidebarDialogs.renameThreadTitle
        VStack(spacing: 0) {
            ZStack(alignment: .top) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .top) {
                        EdgeFadeOverlay(
                            edge: .top,
                            height: SidebarMetrics.floatingHeaderHeight(showsSearch: isSearchVisible) + WindowLayout.edgeFadeFeather,
                            edgeInset: WindowLayout.sidebarHeaderHeight,
                            color: DS.Surface.sidebarBackground
                        )
                        .allowsHitTesting(false)
                    }
                // 顶部控件透明悬浮在列表之上，不画不透明背景块
                VStack(spacing: 0) {
                    SidebarHeader(
                        state: state,
                        newMenuAnchor: newMenuAnchor,
                        moreMenuAnchor: moreMenuAnchor,
                        isSearchVisible: isSearchVisible,
                        isMoreFilterActive: isMoreFilterActive,
                        onToggleSearch: { toggleSearch() },
                        onNewAction: { presentNewMenu() },
                        onMoreAction: { presentMoreMenu() }
                    )
                    if isSearchVisible {
                        SidebarSearchBar(
                            search: state.homeSearch,
                            placeholder: L("搜索", "Search"),
                            focusToken: state.sidebarSearchFocusRevision,
                            onEscape: { handleSearchEscape() }
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            SidebarFooter(
                state: state,
                onShowShortcuts: { state.shortcutsToggleRevision += 1 },
                onOpenSettings: actions.onOpenSettings,
                onOpenServerSettings: actions.onOpenServerSettings ?? actions.onOpenSettings
            )
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 不透明纯色侧栏：铺满整高（含红绿灯标题栏区域），禁止底色层拦截命中以免挡住 AppKit 原生标题栏拖动
        .background {
            DS.Surface.sidebarBackground
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(DS.Stroke.sidebarSeparator)
                .frame(width: DS.Stroke.thin)
                .allowsHitTesting(false)
        }
        .onChange(of: state.sortedConnections.map(\.id), initial: true) { _, _ in
            state.reconcileServerFilter()
        }
        .onChange(of: state.sidebarSearchFocusRevision) { _, _ in
            // ⌘F：展开搜索框；已挂载时由 focusToken 变化聚焦，首次挂载由 makeNSView 立即聚焦
            _ = searchPresentation.focusShortcut()
        }
        .onChange(of: state.mainNavigation.section) { _, _ in
            searchPresentation.sectionChanged(query: state.homeSearch.query)
        }
        .confirmationDialog(
            L("删除「\(pendingDeleteBot?.bot.name ?? "")」？", "Delete \"\(pendingDeleteBot?.bot.name ?? "")\"?"),
            isPresented: Binding(
                get: { pendingDeleteBot != nil },
                set: { if !$0 { pendingDeleteBot = nil } }
            ),
            presenting: pendingDeleteBot
        ) { pending in
            Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                state.deleteBot(pending.bot, purgeData: false, on: pending.connection)
                actions.onBotDeleted(pending.ref)
                pendingDeleteBot = nil
            }
            Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                state.deleteBot(pending.bot, purgeData: true, on: pending.connection)
                actions.onBotDeleted(pending.ref)
                pendingDeleteBot = nil
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingDeleteBot = nil }
        } message: { _ in
            Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
        }
        .onChange(of: state.newProjectToggleRevision) { _, _ in
            handleNewProjectTrigger()
        }
        .onChange(of: state.newBotToggleRevision) { _, _ in
            handleNewBotTrigger()
        }
        .macSheet(item: $newProjectConnection, sizing: .compact) { connection, size in
            // 固定顶栏与底部取消/创建按钮，仅中间表单区随窗口矮小时滚动（复用 SheetHeader）
            VStack(spacing: 0) {
                SheetHeader(title: L("新建项目", "New Project")) {
                    newProjectConnection = nil
                }
                ProjectCreateForm(
                    session: connection.session,
                    onSubmit: { name, dir, leadId, newLead in
                        guard let project = await connection.session.createProject(
                            name: name, dir: dir, leadBotId: leadId, newLead: newLead
                        ) else { return false }
                        newProjectConnection = nil
                        state.openProjectInMain(ProjectHomeRef(serverId: connection.id, projectId: project.id))
                        return true
                    },
                    onCancel: { newProjectConnection = nil }
                )
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(DS.Surface.pageBackground)
        }
        .macSheet(
            item: Binding(
                get: { sidebarDialogs.projectInfoHome },
                set: { sidebarDialogs.projectInfoHome = $0 }
            ),
            sizing: .form
        ) { home, size in
            if let connection = state.pool.connection(for: home.serverId) {
                ProjectInfoSheet(
                    session: connection.session,
                    projectId: home.projectId,
                    size: size,
                    onClose: { sidebarDialogs.projectInfoHome = nil },
                    onOpenThread: { threadId in
                        state.openProjectInMain(
                            home,
                            conversationRef: ConversationRef(serverId: connection.id, conversationId: threadId)
                        )
                    }
                )
            }
        }
        .projectThreadRenameAlert(
            session: renameSession,
            pendingThread: Binding(
                get: { sidebarDialogs.pendingRenameThread },
                set: { if $0 == nil { sidebarDialogs.clearRename() } }
            ),
            title: Binding(
                get: { sidebarDialogs.renameThreadTitle },
                set: { sidebarDialogs.renameThreadTitle = $0 }
            )
        )
    }

    /// 搜索框是否可见：主动展开或搜索词非空
    private var isSearchVisible: Bool {
        searchPresentation.isVisible(query: state.homeSearch.query)
    }

    /// 顶部搜索按钮：收起态展开聚焦，展开态清空并收起
    private func toggleSearch() {
        let effect = searchPresentation.toggle(query: state.homeSearch.query)
        if effect != .presentAndFocus {
            state.homeSearch.query = ""
        }
    }

    /// 搜索框内 Esc：有搜索词时清空并保持展开，空搜索词时收起
    private func handleSearchEscape() {
        let effect = searchPresentation.escape(query: state.homeSearch.query)
        if effect != .presentAndFocus {
            state.homeSearch.query = ""
        }
    }

    /// 重命名弹窗所属连接的会话（连接已移除时为 nil）
    private var renameSession: EngineSession? {
        sidebarDialogs.pendingRenameServerId.flatMap { state.pool.connection(for: $0)?.session }
    }

    /// 列表区域是否由统一表格承载（对话 / 项目 / 搜索），制品筛选短列表保持 SwiftUI
    private var usesSidebarTable: Bool {
        state.homeSearch.isSearchActive || state.mainNavigation.section != .artifacts
    }

    /// 统一表格当前列表模式：搜索优先于三入口
    private var sidebarTableMode: SidebarListMode {
        if state.homeSearch.isSearchActive { return .search }
        return state.mainNavigation.section == .projects ? .projects : .conversations
    }

    @ViewBuilder
    private var content: some View {
        if usesSidebarTable {
            SidebarTableContainer(
                state: state,
                actions: actions,
                dialogs: sidebarDialogs,
                treeState: sidebarTreeState,
                mode: sidebarTableMode,
                showsSearch: isSearchVisible,
                onRequestDeleteBot: { bot, ref, connection in
                    pendingDeleteBot = SidebarPendingBotDelete(bot: bot, ref: ref, connection: connection)
                }
            )
        } else {
            SidebarArtifactFilterList(state: state, showsSearch: isSearchVisible)
        }
    }

    /// 当前「更多」菜单中是否有激活的筛选条件（用于高亮按钮图标）
    private var isMoreFilterActive: Bool {
        switch state.mainNavigation.section {
        case .projects:
            return state.activeServerFilterId != nil || state.clientPreferences.projectFilter != .all
        case .artifacts:
            return state.activeServerFilterId != nil || state.artifactModel.selectedKind != .all
        case .chats:
            return state.activeServerFilterId != nil || state.clientPreferences.conversationFilter != .all
        }
    }

    /// 供「更多」菜单复用的服务器筛选条目
    private var serverFilterItems: [ServerFilterMenuItem] {
        state.sortedConnections.map { connection in
            ServerFilterMenuItem(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                symbolName: state.serverIcon(for: connection.id).symbolName
            )
        }
    }

    /// 对话 / 项目 / 制品「更多」菜单（排序与筛选统一收口，与 iOS 共用 ListMoreMenu.model / ArtifactMoreMenu）
    private func presentMoreMenu() {
        let model: MenuModel
        switch state.mainNavigation.section {
        case .projects:
            model = ListMoreMenu.model(
                selectedSort: state.clientPreferences.projectSortOrder,
                onSelectSort: { state.setProjectSortOrder($0) },
                selectedFilter: state.clientPreferences.projectFilter,
                onSelectFilter: { state.setClientPreference(\.projectFilter, $0) },
                servers: serverFilterItems,
                selectedServerId: state.activeServerFilterId,
                onSelectServer: { state.setServerFilter($0) }
            )
        case .artifacts:
            let artifactModel = state.artifactModel
            model = ArtifactMoreMenu.model(
                selectedLayout: state.clientPreferences.artifactLayout,
                onSelectLayout: { state.setClientPreference(\.artifactLayout, $0) },
                selectedSort: state.clientPreferences.artifactSortOrder,
                onSelectSort: { state.setArtifactSortOrder($0) },
                selectedKind: artifactModel.selectedKind,
                countForKind: { artifactModel.count(for: $0) },
                onSelectKind: { artifactModel.selectedKind = $0 },
                servers: serverFilterItems,
                selectedServerId: state.activeServerFilterId,
                onSelectServer: { state.setServerFilter($0) }
            )
        case .chats:
            model = ListMoreMenu.model(
                selectedSort: state.clientPreferences.conversationSortOrder,
                onSelectSort: { state.setClientPreference(\.conversationSortOrder, $0) },
                selectedFilter: state.clientPreferences.conversationFilter,
                onSelectFilter: { state.setClientPreference(\.conversationFilter, $0) },
                servers: serverFilterItems,
                selectedServerId: state.activeServerFilterId,
                onSelectServer: { state.setServerFilter($0) }
            )
        }
        NativeMenuPresenter.present(model, from: moreMenuAnchor, placement: .belowTrailing)
    }

    /// ⇧⌘N 新建项目：与点击项目入口「+」一致（单服直接弹表单，多服未筛选切到项目入口并弹出服务器选择菜单）
    private func handleNewProjectTrigger() {
        if state.filteredConnections.count == 1, let connection = state.filteredConnections.first {
            newProjectConnection = connection
            return
        }
        if state.mainNavigation.section != .projects {
            state.selectSection(.projects)
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.shortcutMenuPresentationDelay)
            NativeMenuPresenter.present(projectCreateMenu(), from: newMenuAnchor, placement: .belowTrailing)
        }
    }

    /// ⌃⌘N 新建 Bot：与点击对话入口「+」一致；制品入口侧栏「+」隐藏时先切回对话入口再弹出菜单
    private func handleNewBotTrigger() {
        if state.mainNavigation.section == .artifacts {
            state.selectSection(.chats)
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.shortcutMenuPresentationDelay)
            NativeMenuPresenter.present(botCreateMenu(), from: newMenuAnchor, placement: .belowTrailing)
        }
    }

    /// 上下文「+」新建：对话只建 Bot，项目只建项目（单服直接弹表单，多服未筛选先选服务器），制品隐藏
    private func presentNewMenu() {
        switch state.mainNavigation.section {
        case .chats:
            NativeMenuPresenter.present(botCreateMenu(), from: newMenuAnchor, placement: .belowTrailing)
        case .projects:
            if state.filteredConnections.count == 1, let connection = state.filteredConnections.first {
                newProjectConnection = connection
            } else {
                NativeMenuPresenter.present(projectCreateMenu(), from: newMenuAnchor, placement: .belowTrailing)
            }
        case .artifacts:
            break
        }
    }

    /// 某连接上可用于新建 Bot 的 Agent（本机用登录 shell 探测结果，远程用 server 报告的已安装集合）
    private func creatableAgents(on connection: MacConnection) -> [ExternalAgent] {
        if connection.id == ServerIdentifier.local { return installedAgents }
        return connection.session.mirror.creatableAgents
    }

    /// 对话入口新建菜单：只列新建 Bot（单服直接列出，多服按服务器分组）
    private func botCreateMenu() -> MenuModel {
        let servers = state.sortedConnections.map { connection in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: creatableAgents(on: connection),
                isConnected: connection.isConnected,
                onSelectAgent: { agent in state.createBot(agent: agent, on: connection) },
                onCreateProject: nil
            )
        }
        return ServerCreateMenu.model(servers: servers, showsEmptyAgentHintInSingleServer: true)
    }

    /// 项目入口多服未筛选时的服务器选择菜单：每台服务器只提供「新建项目」
    private func projectCreateMenu() -> MenuModel {
        let servers = state.sortedConnections.map { connection in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: [],
                isConnected: true,
                onSelectAgent: { _ in },
                onCreateProject: { newProjectConnection = connection }
            )
        }
        return ServerCreateMenu.model(servers: servers)
    }
}

/// 侧栏顶部：红绿灯同行右侧为独立「+」新建与「搜索 + 更多」按钮组（同 iOS 顶栏：按钮组共享同一玻璃胶囊），下方三段入口切换器
private struct SidebarHeader: View {
    @Bindable var state: AppState
    let newMenuAnchor: NativeMenuAnchorBox
    let moreMenuAnchor: NativeMenuAnchorBox
    let isSearchVisible: Bool
    let isMoreFilterActive: Bool
    let onToggleSearch: () -> Void
    let onNewAction: () -> Void
    let onMoreAction: () -> Void

    private var section: MainSection { state.mainNavigation.section }

    private var createLabel: String {
        switch section {
        case .chats: return L("新建 Bot", "New Bot")
        case .projects: return L("新建项目", "New Project")
        case .artifacts: return L("新建", "New")
        }
    }

    private var createHelp: String {
        switch section {
        case .chats: return L("新建 Bot (⌃⌘N)", "New Bot (⌃⌘N)")
        case .projects: return L("新建项目 (⇧⌘N)", "New Project (⇧⌘N)")
        case .artifacts: return createLabel
        }
    }

    var body: some View {
        VStack(spacing: DS.Spacing.md) {
            // 顶部与红绿灯同行：左侧留出红绿灯安全区，右侧为独立「+」与「搜索 + 更多」按钮组（三个入口都有「更多」）
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                GlassEffectContainer(spacing: DS.Spacing.sm) {
                    HStack(spacing: DS.Spacing.sm) {
                        if section != .artifacts {
                            createButton
                                .glassEffect(.regular.interactive(), in: .circle)
                        }
                        HStack(spacing: 0) {
                            searchButton
                            moreButton
                        }
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                }
            }
            .frame(height: WindowLayout.controlHeight)
            .padding(.top, WindowLayout.edgeVerticalInset)
            SidebarSectionSwitcher(state: state)
        }
        .padding(.horizontal, SidebarMetrics.horizontalPadding)
    }

    /// 「更多」按钮（按钮组内，收口排序与筛选；存在激活筛选时品牌色高亮）
    private var moreButton: some View {
        Button(action: onMoreAction) {
            Image(systemName: ListMoreMenu.symbolName)
                .font(.system(size: DS.FontSize.lg, weight: .semibold))
                .foregroundStyle(isMoreFilterActive ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .nativeMenuAnchor(moreMenuAnchor)
        .accessibilityLabel(ListMoreMenu.buttonTitle)
        .help(ListMoreMenu.buttonTitle)
    }

    /// 搜索按钮（按钮组内，玻璃底由组提供）：与新建按钮同尺寸，展开态图标用品牌色
    private var searchButton: some View {
        Button(action: onToggleSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: DS.FontSize.lg, weight: .semibold))
                .foregroundStyle(isSearchVisible ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("搜索", "Search"))
        .help(L("搜索 (⌘F)", "Search (⌘F)"))
    }

    /// 上下文新建按钮（制品入口隐藏；圆形玻璃底在调用处挂载）
    private var createButton: some View {
        Button(action: onNewAction) {
            Image(systemName: "plus")
                .font(.system(size: DS.FontSize.lg, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .nativeMenuAnchor(newMenuAnchor)
        .accessibilityLabel(createLabel)
        .help(createHelp)
    }
}

/// 侧栏搜索框宿主：绑定共享搜索模型并放在分段切换器下方
private struct SidebarSearchBar: View {
    @Bindable var search: HomeSearchModel<ConversationModels>
    let placeholder: String
    let focusToken: Int
    let onEscape: () -> Void

    var body: some View {
        SidebarSearchField(text: $search.query, placeholder: placeholder, focusToken: focusToken, onEscape: onEscape)
            .frame(height: SidebarMetrics.searchFieldHeight)
            .padding(.horizontal, SidebarMetrics.horizontalPadding)
            .padding(.top, DS.Spacing.md)
    }
}
