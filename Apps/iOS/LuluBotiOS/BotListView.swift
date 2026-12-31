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
/// 项目分区只展示活跃项目与已归档只读入口，点击项目一律进入项目主页
struct BotListView: View {
    @Bindable var state: MobileState
    let section: HomeSection
    @Bindable var filter: HomeFilterState
    let onSelectConversation: (ConversationRef) -> Void
    let onOpenConversationFromRoot: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onNewProjectThread: (ServerConnection<ConversationModels>, String, Bot) -> Void
    let onOpenProjectThread: (ServerConnection<ConversationModels>, String, String) -> Void
    let onOpenSettings: () -> Void
    @State private var didOpenDebugInitialBot = false
    @State private var didOpenDebugProject = false
    @State private var didPresentDebugCreateProject = false
    /// 正在新建项目的服务器连接
    @State private var newProjectConnection: ServerConnection<ConversationModels>?
    /// 长按项目行打开「项目信息」sheet 对应的项目引用
    @State private var projectInfoTarget: ProjectInfoTarget?
    /// 已归档项目只读列表 sheet 是否展开
    @State private var isArchivedSheetPresented = false
    /// 对话列表长按「删除 Bot」待二次确认的目标
    @State private var pendingDeleteBot: PendingDeleteBot?

    private struct PendingDeleteBot {
        let bot: Bot
        let session: EngineSession
    }

    private struct ProjectInfoTarget: Identifiable {
        let id: String
        let connection: ServerConnection<ConversationModels>
        let projectId: String
    }

    private static var avatarSize: CGFloat { BotListRowMetrics.avatarSize }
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

    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_PROJECT 为 1 时自动打开首个活跃项目（截图验收用）
    private static var debugOpensProject: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_PROJECT"] == "1"
        #else
        false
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
                moreMenu: section == .projects ? toolbarProjectMoreMenu : nil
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
        .sheet(isPresented: $isArchivedSheetPresented) {
            let items = filteredArchivedItems()
            let showsServerName = isMultiServer && activeServerFilterId == nil
            ArchivedProjectsSheet(
                items: items,
                serverName: { showsServerName ? state.serverTitle(for: $0.connection.id) : nil },
                onSelect: { item in
                    isArchivedSheetPresented = false
                    onOpenProject(item.connection, item.project.id)
                }
            )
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
        // 调试构建：拿到快照后直接打开指定 Bot / 首个项目或展开新建项目表单
        .onChange(of: state.snapshotLoadedServerIds, initial: true) { _, _ in
            openDebugInitialBotIfNeeded()
            openDebugProjectIfNeeded()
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

    /// 项目分区：与对话分区同款通栏行，每个活跃项目一行，末尾按需附归档入口
    private var projectList: some View {
        let activeProjects = filteredProjectItems()
        let archivedCount = filteredConnections.reduce(0) { $0 + $1.session.mirror.archivedProjects.count }
        let showsServerName = isMultiServer && activeServerFilterId == nil
        return List {
            ForEach(activeProjects, id: \.id) { item in
                projectButton(
                    item,
                    serverName: showsServerName ? state.serverTitle(for: item.connection.id) : nil,
                    isFirst: item.id == activeProjects.first?.id
                )
            }
            if archivedCount > 0 {
                archivedEntryButton(count: archivedCount, isFirst: activeProjects.isEmpty)
            }
        }
        .overlay {
            if activeProjects.isEmpty && archivedCount == 0 {
                projectEmptyOverlay()
            }
        }
    }

    private func projectButton(
        _ item: ServerProjectItem<ConversationModels>,
        serverName: String?,
        isFirst: Bool
    ) -> some View {
        Button {
            onOpenProject(item.connection, item.project.id)
        } label: {
            ProjectListItemRow(data: item.listItem, serverName: serverName)
                // 分隔线两端对齐行正文，与对话分区一致
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
        .tint(.primary)
        .environment(\.remoteFiles, item.connection.session.remoteFiles)
        .listRowInsets(Self.rowInsets)
        // 列表顶部不画分隔线
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        .listRowBackground(DS.Surface.pageBackground)
        .nativeContextActions {
            projectContextMenu(connection: item.connection, project: item.project)
        }
    }

    /// 列表末尾的已归档项目入口行
    private func archivedEntryButton(count: Int, isFirst: Bool) -> some View {
        Button {
            isArchivedSheetPresented = true
        } label: {
            HStack(spacing: DS.Spacing.md) {
                Image(systemName: "archivebox")
                    .font(.body)
                    .foregroundStyle(.secondary)
                Text(L("已归档项目", "Archived Projects"))
                    .foregroundStyle(.primary)
                Spacer(minLength: DS.Spacing.xs)
                Text("\(count)")
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        }
        .tint(.primary)
        .listRowInsets(Self.rowInsets)
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        .listRowBackground(DS.Surface.pageBackground)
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

    /// 项目行长按菜单：新建会话（活跃） │ 项目信息
    private func projectContextMenu(connection: ServerConnection<ConversationModels>, project: Project) -> MenuModel {
        var createSection: [MenuElement] = []
        if project.status == .active {
            let members = connection.session.mirror.members(of: project.id)
            if let bot = ProjectNewThreadMenu.directBot(for: members) {
                createSection.append(.action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                    onNewProjectThread(connection, project.id, bot)
                })
            } else {
                createSection.append(.submenu(
                    title: L("新建会话", "New Session"),
                    icon: .systemImage("plus.bubble"),
                    elements: ProjectNewThreadMenu.elements(members: members) { bot in
                        onNewProjectThread(connection, project.id, bot)
                    }
                ))
            }
        }
        let infoSection: [MenuElement] = [
            .action(title: L("项目信息", "Project Info"), icon: .systemImage("info.circle")) {
                projectInfoTarget = ProjectInfoTarget(
                    id: "\(connection.id)|\(project.id)",
                    connection: connection,
                    projectId: project.id
                )
            },
        ]
        return MenuModel.sectioned([createSection, infoSection], remoteFiles: connection.session.remoteFiles)
    }

    @ViewBuilder
    private func projectEmptyOverlay() -> some View {
        if activeServerFilterId != nil {
            ContentUnavailableView(
                L("暂无项目", "No Projects"),
                systemImage: "line.3.horizontal.decrease.circle",
                description: Text(L("切换筛选查看其他服务端", "Switch filter to view other servers"))
            )
        } else if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
            ContentUnavailableView(
                L("还没有项目", "No Projects Yet"),
                systemImage: "folder.badge.plus",
                description: Text(L("点右上角 + 新建一个项目", "Tap + at the top to create a project"))
            )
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
            row(ServerConversationItem(ref: entry.ref, connection: entry.connection, target: entry.target))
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
            let target = entry.target
            let pinned = mirror.isPinned(target.id)
            var stateActions: [MenuElement] = [
                .action(
                    title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                    icon: .systemImage(pinned ? "pin.slash" : "pin")
                ) {
                    if let request = mirror.togglePin(target.id) { session.perform(request) }
                }
            ]
            if mirror.unreadCount(forBot: target.bot) > 0 {
                stateActions.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                    for thread in mirror.openThreads(for: target.bot.id) {
                        session.markRead(conversationId: thread.id)
                    }
                })
            } else if !mirror.tasks(for: target.id).isEmpty {
                stateActions.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                    session.markUnread(conversationId: target.id)
                })
            }
            let createActions: [MenuElement] = [
                .action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                    Task {
                        if let thread = await session.createThread(botId: target.bot.id) {
                            onSelectConversation(ConversationRef(serverId: entry.connection.id, conversationId: thread.id))
                        }
                    }
                }
            ]
            let deleteActions: [MenuElement] = target.bot.isLead ? [] : [
                .action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                    pendingDeleteBot = PendingDeleteBot(bot: target.bot, session: session)
                }
            ]
            return MenuModel.sectioned([createActions, stateActions, deleteActions])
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
                ContentUnavailableView(
                    L("暂无对话", "No Chats"),
                    systemImage: "line.3.horizontal.decrease.circle",
                    description: Text(L("切换筛选查看其他服务端", "Switch filter to view other servers"))
                )
            } else if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
                ContentUnavailableView(
                    L("还没有 Bot", "No Bots Yet"),
                    systemImage: "person.crop.circle.badge.plus",
                    description: Text(L("点右上角 + 新建一个 Bot", "Tap + at the top to create a Bot"))
                )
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

    private func openDebugProjectIfNeeded() {
        guard !didOpenDebugProject, Self.debugOpensProject, section == .projects else { return }
        guard let first = filteredProjectItems().first else { return }
        didOpenDebugProject = true
        onOpenProject(first.connection, first.project.id)
    }

    private func presentDebugCreateProjectIfNeeded() {
        guard !didPresentDebugCreateProject, Self.debugPresentsCreateProject, newProjectConnection == nil else { return }
        guard let connection = filteredConnections.first(where: { $0.session.mirror.hasLoadedSnapshot }) else { return }
        didPresentDebugCreateProject = true
        newProjectConnection = connection
    }

    private func row(_ item: ServerConversationItem<ConversationModels>) -> some View {
        let data = item.listItem
        return ConversationRow(
            title: data.bot.name,
            subtitle: data.subtitle,
            date: data.lastActivity,
            isPinned: data.isPinned,
            unreadCount: data.unreadCount
        ) {
            BotAvatar(bot: data.bot, size: Self.avatarSize, status: data.badgeState)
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
    /// 列表行左右外边距（标准 iOS 列表边距）
    static let rowHorizontalInset: CGFloat = 16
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
    static let agentIconSize: CGFloat = DS.FontSize.sm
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
