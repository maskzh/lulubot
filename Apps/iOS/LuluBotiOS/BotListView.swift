import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 首页分区：原生 Tab Bar 各 Tab 的根列表
enum HomeSection {
    /// 长期 Bot 对话列表
    case chats
    /// 活跃项目列表
    case projects
}

/// 会话列表根页：对话分区只展示长期 Bot 跨服务器扁平混排（沿用「信息」风格，按最近更新时间倒序，支持多服务器筛选）；
/// 项目分区为可展开项目会话树（与 Mac 侧栏同构）：活跃项目及其会话子行，末尾可折叠的已归档分区
struct BotListView: View {
    @Bindable var state: MobileState
    let section: HomeSection
    @Bindable var filter: HomeFilterState
    let projectTree: ProjectTreeState
    let onSelectConversation: (ConversationRef) -> Void
    let onOpenConversationFromRoot: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onNewProjectThread: (ServerConnection<ConversationModels>, String, Bot) -> Void
    let onOpenProjectThread: (ServerConnection<ConversationModels>, String, String) -> Void
    let onOpenSettings: () -> Void
    /// 在当前页顶栏原地展开搜索框
    let onOpenSearch: () -> Void
    @State private var didOpenDebugInitialBot = false
    @State private var didPresentDebugCreateProject = false
    /// 正在新建项目的服务器连接
    @State private var newProjectConnection: ServerConnection<ConversationModels>?
    /// 长按项目行打开「项目信息」sheet 对应的项目引用
    @State private var projectInfoTarget: ProjectInfoTarget?
    /// 项目会话行左滑 / 长按「重命名」待编辑的会话
    @State private var pendingRename: PendingRename?
    /// 重命名输入框文本
    @State private var renameTitle = ""
    /// 对话列表长按「删除 Bot」待二次确认的目标
    @State private var pendingDeleteBot: PendingDeleteBot?

    private struct PendingDeleteBot {
        let bot: Bot
        let session: EngineSession
    }

    private struct PendingRename {
        let thread: BotThread
        let session: EngineSession
    }

    private struct ProjectInfoTarget: Identifiable {
        let id: String
        let connection: ServerConnection<ConversationModels>
        let projectId: String
    }

    private static var rowInsets: EdgeInsets { BotListRowMetrics.rowInsets }

    private var connections: [ServerConnection<ConversationModels>] { state.connections }
    private var isMultiServer: Bool { connections.count >= 2 }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        filter.activeServerId(in: connections)
    }

    /// 筛选后的连接：未筛选时为全部服务器
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        filter.filteredConnections(from: connections)
    }

    /// 扁平会话行（绑定所属服务器连接与会话目标）
    private struct ListEntry: Identifiable {
        let id: String
        let ref: ConversationRef
        let connection: ServerConnection<ConversationModels>
        let target: ChatTarget
    }

    private var entries: [ListEntry] {
        // 置顶优先 + 按最近更新时间倒序跨服混排（与 Mac 共用连接池内的统一排序实现），再按服务器筛选；只含长期 Bot
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.sortedConversations().filter { visibleIds.contains($0.connection.id) }.map { item in
            ListEntry(id: item.ref.compositeKey, ref: item.ref, connection: item.connection, target: item.target)
        }
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_BOT 指定启动后直接打开的 Bot（截图验收用）
    private static var debugInitialBotId: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_BOT"]
        #else
        nil
        #endif
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_CREATE_PROJECT 为 1 时自动展开新建项目表单（截图验收用）
    private static var debugPresentsCreateProject: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_CREATE_PROJECT"] == "1"
        #else
        false
        #endif
    }

    var body: some View {
        listContent
        .onChange(of: connections.map(\.id), initial: true) { _, _ in
            filter.reconcile(with: connections)
        }
        .background(
            BotListToolbarBridge(
                serverIcon: homeServerIcon,
                status: toolbarStatus,
                showsCreate: true,
                canCreate: canCreate,
                showsFilter: section == .chats && isMultiServer,
                isFilterActive: activeServerFilterId != nil,
                onOpenSettings: onOpenSettings,
                createAction: projectCreateAction,
                createAccessibilityLabel: section == .projects
                    ? L("新建项目", "New Project")
                    : L("新建 Bot", "New Bot"),
                createMenu: toolbarCreateMenu,
                filterMenu: toolbarFilterMenu,
                showsServerStatus: section == .chats,
                showsMore: section == .projects,
                isMoreActive: activeServerFilterId != nil,
                moreMenu: section == .projects ? toolbarProjectMoreMenu : nil,
                onOpenSearch: onOpenSearch
            )
            .allowsHitTesting(false)
        )
        .sheet(isPresented: Binding(
            get: { newProjectConnection != nil },
            set: { if !$0 { newProjectConnection = nil } }
        )) {
            if let connection = newProjectConnection {
                ProjectCreateSheet(
                    session: connection.session,
                    onSubmit: { name, dir, leadId in
                        guard let project = await connection.session.createProject(
                            name: name, dir: dir, leadBotId: leadId
                        ) else { return false }
                        newProjectConnection = nil
                        onOpenProject(connection, project.id)
                        return true
                    },
                    onCancel: { newProjectConnection = nil }
                )
            }
        }
        .sheet(item: $projectInfoTarget) { target in
            NavigationStack {
                ProjectInfoView(
                    session: target.connection.session,
                    projectId: target.projectId,
                    onOpenThread: { threadId in
                        projectInfoTarget = nil
                        onOpenProjectThread(target.connection, target.projectId, threadId)
                    }
                )
                .navigationTitle(L("项目信息", "Project Info"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .close) { projectInfoTarget = nil }
                    }
                }
            }
            .environment(\.remoteFiles, target.connection.session.remoteFiles)
        }
        .alert(
            L("重命名会话", "Rename Session"),
            isPresented: Binding(
                get: { pendingRename != nil },
                set: { if !$0 { pendingRename = nil } }
            ),
            presenting: pendingRename
        ) { target in
            TextField(L("会话名称", "Session Name"), text: $renameTitle)
            Button(L("取消", "Cancel"), role: .cancel) { pendingRename = nil }
            Button(L("确定", "OK")) {
                let trimmed = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { target.session.perform(.renameThread(threadId: target.thread.id, title: trimmed)) }
                pendingRename = nil
            }
        }
        .botDeleteAlert(
            pendingDelete: Binding(
                get: { pendingDeleteBot?.bot },
                set: { if $0 == nil { pendingDeleteBot = nil } }
            )
        ) { target, purgeData in
            pendingDeleteBot?.session.perform(.deleteBot(target, purgeData: purgeData))
            pendingDeleteBot = nil
        }
        // 调试构建：拿到快照后直接打开指定 Bot 或展开新建项目表单
        .onChange(of: state.snapshotLoadedServerIds, initial: true) { _, _ in
            openDebugInitialBotIfNeeded()
            presentDebugCreateProjectIfNeeded()
        }
    }

    /// 首页两个分区统一为 `.plain` 通栏原生列表（与「信息」同构）
    private var listContent: some View {
        Group {
            if section == .projects {
                projectList
            } else {
                chatList
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollContentBackground(.hidden)
        .background(DS.Surface.pageBackground)
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: - 对话分区列表

    private var chatList: some View {
        let allEntries = entries
        return List {
            ForEach(allEntries) { entry in
                entryButton(entry, isFirst: entry.id == allEntries.first?.id)
            }
        }
        .overlay {
            if allEntries.isEmpty {
                listOverlay(isEmpty: true)
            }
        }
    }

    // MARK: - 项目分区

    /// 项目分区：与「对话」同款 plain 列表，每个项目一个分区，分组头吸顶（整条浅灰分组带），
    /// 活跃项目在前，末尾附可折叠的已归档分区；定位请求滚到目标项目分区
    private var projectList: some View {
        let activeProjects = filteredProjectItems()
        let archivedProjects = filteredArchivedItems()
        let showsServerName = isMultiServer && activeServerFilterId == nil
        return ScrollViewReader { proxy in
            List {
                ForEach(activeProjects, id: \.id) { item in
                    projectSection(item, serverName: showsServerName ? state.serverTitle(for: item.connection.id) : nil)
                }
                if !archivedProjects.isEmpty {
                    Section {
                        EmptyView()
                    } header: {
                        ProjectTreeArchivedHeader(
                            count: archivedProjects.count,
                            isExpanded: projectTree.showsArchived,
                            onToggle: { withAnimation(DS.Motion.standard) { projectTree.showsArchived.toggle() } }
                        )
                        .listRowInsets(EdgeInsets())
                    }
                    if projectTree.showsArchived {
                        ForEach(archivedProjects, id: \.id) { item in
                            projectSection(item, serverName: showsServerName ? state.serverTitle(for: item.connection.id) : nil)
                        }
                    }
                }
            }
            .onChange(of: projectTree.revealTarget, initial: true) { _, target in
                guard let target else { return }
                projectTree.revealTarget = nil
                // 等展开后的行插入列表再滚动
                Task { @MainActor in
                    withAnimation(DS.Motion.standard) { proxy.scrollTo(target.compositeKey, anchor: .top) }
                }
            }
        }
        .overlay {
            if activeProjects.isEmpty && archivedProjects.isEmpty {
                projectEmptyOverlay()
            }
        }
    }

    /// 单个项目分区：分组头为项目行（图标、名称与元信息、圆形 +、折叠指示，长按项目菜单），展开时列出会话子行
    private func projectSection(_ item: ServerProjectItem<ConversationModels>, serverName: String?) -> some View {
        let connection = item.connection
        let session = connection.session
        let projectId = item.project.id
        let home = ProjectHomeRef(serverId: connection.id, projectId: projectId)
        let isExpanded = projectTree.expansion.isExpanded(home, in: session.mirror)
        let rows = isExpanded ? session.mirror.projectWindowRows(projectId: projectId) : []
        return Section {
            if isExpanded {
                if rows.isEmpty {
                    ProjectTreeEmptyRow()
                        .listRowInsets(BotListRowMetrics.projectThreadRowInsets)
                        .listRowSeparator(.hidden)
                        .listRowBackground(DS.Surface.pageBackground)
                } else {
                    ForEach(rows) { row in
                        ProjectTreeThreadRow(
                            session: session,
                            row: row,
                            isProjectActive: item.project.status == .active,
                            onOpen: { onOpenProjectThread(connection, projectId, row.id) },
                            onRename: { thread in
                                renameTitle = thread.title
                                pendingRename = PendingRename(thread: thread, session: session)
                            }
                        )
                        .environment(\.remoteFiles, session.remoteFiles)
                        .listRowInsets(BotListRowMetrics.projectThreadRowInsets)
                        // 分区内首条与末条不画外侧分隔线，交给分组带区分
                        .listRowSeparator(.hidden, edges: Self.outerSeparatorEdges(row.id, in: rows.map(\.id)))
                        .listRowBackground(DS.Surface.pageBackground)
                    }
                }
            }
        } header: {
            ProjectTreeParentRow(
                data: item.listItem,
                serverName: serverName,
                isExpanded: isExpanded,
                members: session.mirror.members(of: projectId),
                remoteFiles: session.remoteFiles,
                onToggle: {
                    withAnimation(DS.Motion.standard) { projectTree.expansion.toggle(home, in: session.mirror) }
                },
                onNewThread: { bot in onNewProjectThread(connection, projectId, bot) }
            )
            .listRowInsets(EdgeInsets())
            .id(home.compositeKey)
            .environment(\.remoteFiles, session.remoteFiles)
            .nativeContextActions {
                projectContextMenu(connection: connection, project: item.project)
            }
            // 展开后预热最前几条会话的聊天模型，点开即达
            .onChange(of: rows.map(\.id), initial: true) { _, ids in
                if !ids.isEmpty { connection.conversationModels.prewarmProject(projectId) }
            }
        }
        // 分区头默认压成次要灰：提升显著度，项目名与图标保持主前景
        .headerProminence(.increased)
    }

    /// 分区内首条会话隐藏上分隔线、末条隐藏下分隔线（其余不隐藏）
    private static func outerSeparatorEdges(_ id: String, in ids: [String]) -> VerticalEdge.Set {
        var edges: VerticalEdge.Set = []
        if id == ids.first { edges.insert(.top) }
        if id == ids.last { edges.insert(.bottom) }
        return edges
    }

    private func filteredProjectItems() -> [ServerProjectItem<ConversationModels>] {
        filter.activeProjectItems(in: state.pool, order: state.clientPreferences.projectSortOrder)
    }

    /// 项目分区顶栏「更多」菜单（排序与多服筛选统一收口，与 Mac 侧栏共用 ProjectMoreMenu）
    private func toolbarProjectMoreMenu() -> MenuModel {
        let servers = connections.map { connection in
            ServerFilterMenuItem(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                symbolName: state.icon(for: connection.address).symbolName
            )
        }
        return ProjectMoreMenu.model(
            selectedSort: state.clientPreferences.projectSortOrder,
            onSelectSort: { state.setProjectSortOrder($0) },
            servers: servers,
            selectedServerId: activeServerFilterId,
            onSelectServer: { filter.selectedServerId = $0 }
        )
    }

    private func filteredArchivedItems() -> [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.archivedProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    /// 项目行长按菜单：新建会话（活跃） │ 项目信息（与 Mac 侧栏共用 ProjectRowMenu）
    private func projectContextMenu(connection: ServerConnection<ConversationModels>, project: Project) -> MenuModel {
        ProjectRowMenu.model(
            project: project,
            session: connection.session,
            onNewThread: { bot in onNewProjectThread(connection, project.id, bot) },
            onShowInfo: {
                projectInfoTarget = ProjectInfoTarget(
                    id: "\(connection.id)|\(project.id)",
                    connection: connection,
                    projectId: project.id
                )
            }
        )
    }

    @ViewBuilder
    private func emptyStateView(_ state: HomeListEmptyState) -> some View {
        ContentUnavailableView(
            state.title,
            systemImage: state.symbolName,
            description: Text(state.description)
        )
    }

    @ViewBuilder
    private func projectEmptyOverlay() -> some View {
        if activeServerFilterId != nil {
            emptyStateView(.filteredProjects)
        } else if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
            emptyStateView(.emptyProjects)
        } else if let connection = connections.first {
            connectionPlaceholder(for: connection)
        }
    }

    // MARK: - 对话分区

    private func entryButton(_ entry: ListEntry, isFirst: Bool) -> some View {
        let session = entry.connection.session
        let mirror = session.mirror
        return Button {
            onSelectConversation(entry.ref)
        } label: {
            BotListRow(data: ServerConversationItem(ref: entry.ref, connection: entry.connection, target: entry.target).listItem)
                .equatable()
        }
        .tint(.primary)
        .environment(\.remoteFiles, session.remoteFiles)
        .listRowInsets(Self.rowInsets)
        // 列表顶部不画分隔线
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        .listRowBackground(DS.Surface.pageBackground)
        // 同「信息」App：右滑置顶（纯文字抽屉按钮，品牌焦糖色置顶、柔和中性灰取消置顶），长按菜单也能置顶与标已读/未读
        .swipeActions(edge: .leading) {
            pinButton(entry.target, session: session)
                .tint(mirror.isPinned(entry.target.id) ? DS.SwipeAction.neutral : DS.SwipeAction.primary)
        }
        .nativeContextActions {
            let bot = entry.target.bot
            return ConversationRowMenu.model(
                bot: bot,
                session: session,
                onNewThread: {
                    Task {
                        if let thread = await session.createThread(botId: bot.id) {
                            onSelectConversation(ConversationRef(serverId: entry.connection.id, conversationId: thread.id))
                        }
                    }
                },
                onDelete: { pendingDeleteBot = PendingDeleteBot(bot: bot, session: session) }
            )
        }
    }

    @ViewBuilder
    private func pinButton(_ target: ChatTarget, session: EngineSession) -> some View {
        let pinned = session.mirror.isPinned(target.id)
        Button(pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin")) {
            if let request = session.mirror.togglePin(target.id) { session.perform(request) }
        }
    }

    /// 列表空状态占位
    @ViewBuilder
    private func listOverlay(isEmpty: Bool) -> some View {
        if isEmpty {
            if activeServerFilterId != nil {
                emptyStateView(.filteredChats)
            } else if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
                emptyStateView(.emptyChats)
            } else if let connection = connections.first {
                connectionPlaceholder(for: connection)
            }
        }
    }

    /// 顶栏筛选菜单：「全部」加每台服务器（与搜索 Tab、Mac 侧栏共用 `ListMoreMenu.serverFilterMenu`）
    private func toolbarFilterMenu() -> MenuModel {
        let servers = connections.map { connection in
            ServerFilterMenuItem(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                symbolName: state.icon(for: connection.address).symbolName
            )
        }
        return ListMoreMenu.serverFilterMenu(
            servers: servers,
            selectedServerId: activeServerFilterId,
            onSelectServer: { filter.selectedServerId = $0 }
        )
    }

    /// 顶栏「+」菜单：遵循当前服务器筛选，对话分区列新建 Bot，项目分区列「新建项目」
    private func toolbarCreateMenu() -> MenuModel {
        let isProjects = section == .projects
        let servers = filteredConnections.map { connection -> ServerCreateMenuServer in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: isProjects ? [] : connection.session.mirror.creatableAgents,
                isConnected: isProjects || connection.isConnected,
                onSelectAgent: { agent in create(agent: agent, connection: connection) },
                onCreateProject: isProjects ? { newProjectConnection = connection } : nil
            )
        }
        return ServerCreateMenu.model(servers: servers, showsEmptyAgentHintInSingleServer: true)
    }

    /// 项目分区单选服务器（单服或已按某台服务器筛选）时「+」直接弹出新建项目表单，多服未筛选时走菜单选服务器
    private var projectCreateAction: (@MainActor () -> Void)? {
        guard section == .projects, filteredConnections.count == 1, let connection = filteredConnections.first else { return nil }
        return { newProjectConnection = connection }
    }

    private func create(agent: ExternalAgent, connection: ServerConnection<ConversationModels>) {
        Task {
            if let bot = await connection.session.createBot(.createBot(agent: agent)) {
                onSelectConversation(ConversationRef(serverId: connection.id, conversationId: bot.id))
            }
        }
    }

    /// 还没拿到首份快照时的居中空状态：连接中、断开重连或被拒绝，异常时给出去服务器设置的入口
    @ViewBuilder
    private func connectionPlaceholder(for connection: ServerConnection<ConversationModels>) -> some View {
        let session = connection.session
        let serverTitle = state.serverTitle(for: connection.id)
        if let reason = session.remoteRejection {
            ContentUnavailableView {
                Label(L("无法连接", "Can't Connect"), systemImage: ServerConnectionStatus.warningSymbol)
            } description: {
                Text(reason)
            } actions: {
                Button(L("服务端", "Servers")) { onOpenSettings() }
            }
        } else if session.remoteConnected == false {
            ContentUnavailableView {
                Label(L("连接已断开", "Disconnected"), systemImage: "wifi.exclamationmark")
            } description: {
                Text(L("正在重新连接 \(serverTitle)", "Reconnecting to \(serverTitle)"))
            } actions: {
                Button(L("服务端", "Servers")) { onOpenSettings() }
            }
        } else {
            ContentUnavailableView {
                Text(L("正在连接", "Connecting"))
            } description: {
                Text(serverTitle)
            }
        }
    }

    /// 首页连接状态按钮展示的服务器图标：单服或已筛选单服沿用该服务器图标，其余使用云端图标
    private var homeServerIcon: ServerIcon {
        if let connection = filter.focusedConnection(in: connections) {
            return state.icon(for: connection.address)
        }
        return .cloud
    }

    /// 顶部栏连接状态：单服或已筛选单服沿用单连接状态，其余按多服汇总状态展示
    private var toolbarStatus: ServerConnectionStatus {
        if let connection = filter.focusedConnection(in: connections) {
            return ServerConnectionStatus(session: connection.session)
        }
        return ServerConnectionStatus(sessions: connections.map(\.session))
    }

    private var canCreate: Bool {
        if section == .projects { return !filteredConnections.isEmpty }
        return filteredConnections.contains(where: \.isConnected)
    }

    private func openDebugInitialBotIfNeeded() {
        guard !didOpenDebugInitialBot, let id = Self.debugInitialBotId else { return }
        for connection in connections {
            let mirror = connection.session.mirror
            guard mirror.hasLoadedSnapshot, mirror.target(for: id) != nil else { continue }
            didOpenDebugInitialBot = true
            onOpenConversationFromRoot(ConversationRef(serverId: connection.id, conversationId: id))
            return
        }
    }

    private func presentDebugCreateProjectIfNeeded() {
        guard !didPresentDebugCreateProject, Self.debugPresentsCreateProject, newProjectConnection == nil else { return }
        guard let connection = filteredConnections.first(where: { $0.session.mirror.hasLoadedSnapshot }) else { return }
        didPresentDebugCreateProject = true
        newProjectConnection = connection
    }

}

/// 对话列表的一行：只依赖派生好的展示数据，数据不变时跳过重建（与 Mac `SidebarConversationRow` 同构），
/// 后台其他 Bot 推送状态或摘要时不再牵连整屏可见行
private struct BotListRow: View, Equatable {
    let data: ConversationListItemData

    var body: some View {
        ConversationRow(
            title: data.bot.name,
            subtitle: data.subtitle,
            date: data.lastActivity,
            isPinned: data.isPinned,
            unreadCount: data.unreadCount
        ) {
            BotAvatar(bot: data.bot, size: BotListRowMetrics.avatarSize, status: data.badgeState)
        } titleAccessory: {
            if let agent = data.agent {
                AgentBrandIcon(agent: agent, size: BotListRowMetrics.agentIconSize)
                    .accessibilityLabel(agent.name)
            }
            if let modelSummary = data.modelSummary {
                BotModelTag(summary: modelSummary)
            }
            BotScheduleBadge(
                enabledCount: data.enabledScheduleCount,
                alertLevel: data.scheduleAlertLevel
            )
        }
    }
}

/// iOS 首页会话列表行排版尺寸（对齐 Apple「信息」列表舒展比例）
enum BotListRowMetrics {
    /// 首页 Bot 对话列表头像直径（`DS.Avatar.chatList` = iOS 48pt，对齐 Apple「信息」列表且与 Mac 39pt 严格保持 3.00× 等比）
    static let avatarSize: CGFloat = DS.Avatar.chatList
    /// 列表行上下内边距（配合标题与两行摘要，使总行高落在约 84pt 的舒展区间）
    static let rowVerticalInset: CGFloat = 11
    /// 列表行左右外边距（复用 `DS.Spacing.xxl` = iOS 20pt，与项目会话列表及顶栏 / Tab 栏左右边缘对齐）
    static let rowHorizontalInset: CGFloat = DS.Spacing.xxl
    /// 列表行内边距
    static let rowInsets = EdgeInsets(
        top: rowVerticalInset,
        leading: rowHorizontalInset,
        bottom: rowVerticalInset,
        trailing: rowHorizontalInset
    )
    /// 摘要预览固定行数（对齐 Apple「信息」列表的 2 行等高节奏）
    static let previewLineLimit = 2
    /// 头像与右侧正文之间的水平间距（复用 `DS.Spacing.lg` = iOS 12pt，与同端列表及 Mac 侧栏等比对齐）
    static let avatarTextSpacing: CGFloat = DS.Spacing.lg
    /// 标题行与摘要行之间的垂直间距
    static let titleSubtitleSpacing: CGFloat = 4
    /// 摘要两行文本之间的行距
    static let subtitleLineSpacing: CGFloat = 2
    /// 左侧标题/摘要与右侧元信息之间的水平间距
    static let trailingMetaSpacing: CGFloat = 8
    /// 标题名称与右侧附带图标/定时任务标签之间的水平间距
    static let titleAccessorySpacing: CGFloat = DS.Spacing.sm
    /// 标题行右侧元信息（置顶图钉、时间）之间的紧凑间距
    static let headerMetaSpacing: CGFloat = 4
    /// 标题右侧 Agent 品牌图标尺寸（略小于标题字高，与定时任务胶囊协调）
    static let agentIconSize: CGFloat = DS.Control.agentTagIconSize
}

/// 会话列表的一行（对齐 Apple「信息」App 节奏）：头像、标题行（含名称、附带图标与右侧置顶/时间），下方固定两行摘要与右侧未读胶囊
private struct ConversationRow<Avatar: View, TitleAccessory: View>: View {
    let title: String
    let subtitle: String
    /// 结构化第二行摘要；为空时副标题按固定两行占位展示
    var secondarySubtitle: String? = nil
    let date: Date?
    let isPinned: Bool
    let unreadCount: Int
    @ViewBuilder let avatar: Avatar
    @ViewBuilder let titleAccessory: TitleAccessory

    var body: some View {
        HStack(alignment: .center, spacing: BotListRowMetrics.avatarTextSpacing) {
            avatar
            VStack(alignment: .leading, spacing: BotListRowMetrics.titleSubtitleSpacing) {
                HStack(alignment: .center, spacing: BotListRowMetrics.trailingMetaSpacing) {
                    HStack(alignment: .center, spacing: BotListRowMetrics.titleAccessorySpacing) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        titleAccessory
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if isPinned || date != nil {
                        HStack(spacing: BotListRowMetrics.headerMetaSpacing) {
                            if isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityLabel(L("已置顶", "Pinned"))
                            }
                            if let date {
                                Text(ChatTimeFormat.listStamp(date))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: BotListRowMetrics.trailingMetaSpacing) {
                    if let secondarySubtitle {
                        VStack(alignment: .leading, spacing: BotListRowMetrics.subtitleLineSpacing) {
                            Text(subtitle).lineLimit(1)
                            Text(secondarySubtitle).lineLimit(1)
                        }
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(subtitle)
                            .foregroundStyle(.secondary)
                            .fixedPreviewLines(
                                BotListRowMetrics.previewLineLimit,
                                font: .subheadline,
                                lineSpacing: BotListRowMetrics.subtitleLineSpacing
                            )
                    }
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                    }
                }
            }
            // 分隔线两端分别对齐右侧正文左缘与右缘，避免起端侵入头像下方、尾端短于时间戳
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
    }
}
