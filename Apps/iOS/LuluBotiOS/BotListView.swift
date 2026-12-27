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
/// 项目分区只展示活跃项目与已归档只读入口，点击项目进入项目进展页（长按菜单可继续对话直达聊天页）
struct BotListView: View {
    @Bindable var state: MobileState
    let section: HomeSection
    @Bindable var filter: HomeFilterState
    let onSelectConversation: (ConversationRef) -> Void
    let onOpenConversationFromRoot: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProjectProgress: (String, String) -> Void
    let onOpenSettings: () -> Void
    @State private var didOpenDebugInitialBot = false
    @State private var didOpenDebugProject = false
    @State private var didPresentDebugCreateProject = false
    /// 正在新建项目的服务器连接
    @State private var newProjectConnection: ServerConnection<ConversationModels>?
    /// 已归档项目只读列表 sheet 是否展开
    @State private var isArchivedSheetPresented = false

    private static var avatarSize: CGFloat { BotListRowMetrics.avatarSize }
    private static var rowInsets: EdgeInsets { BotListRowMetrics.rowInsets }

    private var connections: [ServerConnection<ConversationModels>] { state.connections }
    private var isMultiServer: Bool { connections.count >= 2 }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        guard let selectedServerId = filter.selectedServerId,
              connections.contains(where: { $0.id == selectedServerId }) else { return nil }
        return selectedServerId
    }

    /// 筛选后的连接：未筛选时为全部服务器
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        guard let serverId = activeServerFilterId else { return connections }
        return connections.filter { $0.id == serverId }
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
        let allEntries = entries
        let activeProjects = filteredProjectItems()
        let archivedItems = filteredArchivedItems()
        List {
            if section == .chats {
                ForEach(allEntries) { entry in
                    entryButton(entry, isFirst: entry.id == allEntries.first?.id)
                }
            } else {
                ForEach(activeProjects, id: \.id) { item in
                    projectRow(item, isFirst: item.id == activeProjects.first?.id)
                }
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if section == .chats {
                if allEntries.isEmpty {
                    listOverlay(isEmpty: true)
                }
            } else if activeProjects.isEmpty {
                projectEmptyOverlay()
            }
        }
        .onChange(of: connections.map(\.id), initial: true) { _, ids in
            if let selected = filter.selectedServerId, !ids.contains(selected) {
                filter.selectedServerId = nil
            }
        }
        .background(
            BotListToolbarBridge(
                serverIcon: homeServerIcon,
                status: toolbarStatus,
                showsCreate: true,
                canCreate: canCreate,
                showsFilter: isMultiServer,
                isFilterActive: activeServerFilterId != nil,
                onOpenSettings: onOpenSettings,
                createAction: projectCreateAction,
                createAccessibilityLabel: section == .projects
                    ? L("新建项目", "New Project")
                    : L("新建 Bot", "New Bot"),
                createMenu: toolbarCreateMenu,
                filterMenu: toolbarFilterMenu,
                showsMore: section == .projects,
                moreMenu: toolbarMoreMenu,
                showsServerStatus: section == .chats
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
                        guard let result = await connection.session.createProjectAndOpenThread(
                            name: name, dir: dir, leadBotId: leadId
                        ) else { return false }
                        newProjectConnection = nil
                        if let threadId = result.threadId {
                            onSelectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
                        }
                        return true
                    },
                    onCancel: { newProjectConnection = nil }
                )
            }
        }
        .sheet(isPresented: $isArchivedSheetPresented) {
            ArchivedProjectsSheet(
                items: archivedItems,
                serverName: { state.serverTitle(for: $0.connection.id) },
                onSelect: { item in
                    isArchivedSheetPresented = false
                    onOpenProjectProgress(item.connection.id, item.project.id)
                }
            )
        }
        // 调试构建：拿到快照后直接打开指定 Bot / 首个项目或展开新建项目表单
        .onChange(of: state.snapshotLoadedServerIds, initial: true) { _, _ in
            openDebugInitialBotIfNeeded()
            openDebugProjectIfNeeded()
            presentDebugCreateProjectIfNeeded()
        }
    }

    // MARK: - 项目分区

    private func filteredProjectItems() -> [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.activeProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    private func filteredArchivedItems() -> [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.archivedProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    /// 项目行与 Bot 会话行完全同构：48pt 项目图标、同样的行距、两行副标题、右侧最近时间与未读角标
    private func projectRow(_ item: ServerProjectItem<ConversationModels>, isFirst: Bool) -> some View {
        Button {
            onOpenProjectProgress(item.connection.id, item.project.id)
        } label: {
            ConversationRow(
                title: item.project.name,
                subtitle: ProjectSubtitle.forOverview(item.overview),
                secondarySubtitle: ProjectSubtitle.secondaryForOverview(item.overview),
                date: latestActivity(for: item),
                isPinned: false,
                unreadCount: item.overview.unreadCount
            ) {
                ProjectIcon(size: Self.avatarSize, isBusy: item.overview.isBusy)
            } titleAccessory: {
                EmptyView()
            }
        }
        .tint(.primary)
        .listRowInsets(Self.rowInsets)
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        .nativeContextActions {
            MenuModel(elements: [
                .action(
                    title: L("继续对话", "Continue"),
                    icon: .systemImage("bubble.left.and.bubble.right")
                ) {
                    openProjectResume(item.project.id, on: item.connection)
                }
            ])
        }
    }

    /// 项目最近活跃时间：取项目内开放话题的最新活跃时间
    private func latestActivity(for item: ServerProjectItem<ConversationModels>) -> Date? {
        item.connection.session.mirror.projectThreads(projectId: item.project.id).map(\.lastActiveAt).max()
    }

    /// 继续对话：解析项目续聊目标并直接进入聊天页（导航宿主负责补齐下层进展页）
    private func openProjectResume(_ projectId: String, on connection: ServerConnection<ConversationModels>) {
        Task { @MainActor in
            guard let threadId = await connection.session.resumeProjectThread(for: projectId) else { return }
            onSelectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
        }
    }

    @ViewBuilder
    private func projectEmptyOverlay() -> some View {
        if !connections.isEmpty && connections.allSatisfy({ $0.session.mirror.hasLoadedSnapshot }) {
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
            row(entry.target.bot, mirror: mirror)
        }
        .tint(.primary)
        .environment(\.remoteFiles, session.remoteFiles)
        .listRowInsets(Self.rowInsets)
        // 列表顶部不画分隔线
        .listRowSeparator(.hidden, edges: isFirst ? .top : [])
        // 同「信息」App：右滑置顶（纯文字抽屉按钮，品牌焦糖色置顶、柔和中性灰取消置顶），长按菜单也能置顶与标已读/未读
        .swipeActions(edge: .leading) {
            pinButton(entry.target, session: session, showsIcon: false)
                .tint(mirror.isPinned(entry.target.id) ? Color.secondary : BrandTheme.accent)
        }
        .nativeContextActions {
            let target = entry.target
            let pinned = mirror.isPinned(target.id)
            var elements: [MenuElement] = [
                .action(
                    title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                    icon: .systemImage(pinned ? "pin.slash" : "pin")
                ) {
                    if let request = mirror.togglePin(target.id) { session.perform(request) }
                }
            ]
            if mirror.unreadCount(forBot: target.bot) > 0 {
                elements.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                    for thread in mirror.openThreads(for: target.bot.id) {
                        session.markRead(conversationId: thread.id)
                    }
                })
            } else if !mirror.tasks(for: target.id).isEmpty {
                elements.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                    session.markUnread(conversationId: target.id)
                })
            }
            return MenuModel(elements: elements)
        }
    }

    @ViewBuilder
    private func pinButton(_ target: ChatTarget, session: EngineSession, showsIcon: Bool = true) -> some View {
        let pinned = session.mirror.isPinned(target.id)
        let title = pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin")
        if showsIcon {
            Button(title, systemImage: pinned ? "pin.slash" : "pin") {
                if let request = session.mirror.togglePin(target.id) { session.perform(request) }
            }
        } else {
            Button(title) {
                if let request = session.mirror.togglePin(target.id) { session.perform(request) }
            }
        }
    }

    /// 列表空状态占位
    @ViewBuilder
    private func listOverlay(isEmpty: Bool) -> some View {
        if isEmpty {
            if activeServerFilterId != nil {
                ContentUnavailableView(
                    L("暂无会话", "No Conversations"),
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

    /// 顶栏筛选菜单：「全部」加每台服务器（当前选中项带勾选态）
    private func toolbarFilterMenu() -> MenuModel {
        let selected = activeServerFilterId
        var elements: [MenuElement] = [
            .action(title: L("全部", "All"), icon: .systemImage(ServerIcon.cloud.symbolName), isChecked: selected == nil) {
                filter.selectedServerId = nil
            }
        ]
        for connection in connections {
            elements.append(.action(
                title: state.serverTitle(for: connection.id),
                icon: .systemImage(state.icon(for: connection.address).symbolName),
                isChecked: selected == connection.id
            ) {
                filter.selectedServerId = connection.id
            })
        }
        return MenuModel(elements: elements)
    }

    /// 项目分区顶栏「⋯」菜单：已归档项目入口（带归档数量副标题）
    private func toolbarMoreMenu() -> MenuModel {
        let count = filteredArchivedItems().count
        return MenuModel(elements: [
            .action(
                title: L("已归档项目", "Archived Projects"),
                subtitle: count > 0 ? L("\(count) 个", "\(count) archived") : nil,
                icon: .systemImage("archivebox")
            ) {
                isArchivedSheetPresented = true
            }
        ])
    }

    /// 顶栏「+」菜单：对话分区只列新建 Bot（多服按服务器分组）；项目分区只列各服务器的「新建项目」
    private func toolbarCreateMenu() -> MenuModel {
        let isProjects = section == .projects
        let servers = connections.map { connection -> ServerCreateMenuServer in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: isProjects ? [] : connection.session.mirror.creatableAgents,
                isConnected: isProjects || connection.isConnected,
                onSelectAgent: { agent in create(agent: agent, connection: connection) },
                onCreateProject: isProjects ? { newProjectConnection = connection } : nil
            )
        }
        return ServerCreateMenu.model(servers: servers)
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

    /// 首页连接状态按钮展示的服务器图标：单服沿用该服务器图标，多服或未连接时使用云端图标
    private var homeServerIcon: ServerIcon {
        if connections.count == 1, let connection = connections.first {
            return state.icon(for: connection.address)
        }
        return .cloud
    }

    /// 顶部栏连接状态：单服沿用单连接状态，多服按汇总状态展示
    private var toolbarStatus: ServerConnectionStatus {
        if connections.count == 1, let connection = connections.first {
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
        onOpenProjectProgress(first.connection.id, first.project.id)
    }

    private func presentDebugCreateProjectIfNeeded() {
        guard !didPresentDebugCreateProject, Self.debugPresentsCreateProject, newProjectConnection == nil else { return }
        guard let connection = filteredConnections.first(where: { $0.session.mirror.hasLoadedSnapshot }) else { return }
        didPresentDebugCreateProject = true
        newProjectConnection = connection
    }

    private func row(_ bot: Bot, mirror: EngineMirror) -> some View {
        let status = mirror.status(of: bot)
        let agent = mirror.agent(for: bot)
        let modelSummary = mirror.modelSummary(for: bot)
        return ConversationRow(
            title: bot.name,
            subtitle: ConversationPreview.subtitle(for: bot, mirror: mirror),
            date: mirror.lastActivity(forBot: bot),
            isPinned: bot.isPinned,
            unreadCount: mirror.unreadCount(forBot: bot)
        ) {
            BotAvatar(bot: bot, size: Self.avatarSize, status: status.state)
        } titleAccessory: {
            if let agent {
                AgentBrandIcon(agent: agent, size: BotListRowMetrics.agentIconSize)
                    .accessibilityLabel(agent.name)
            }
            if let modelSummary {
                BotModelTag(summary: modelSummary)
            }
            BotScheduleBadge(
                enabledCount: mirror.enabledScheduleCount(for: bot),
                alertLevel: mirror.scheduleAlertLevel(for: bot)
            )
        }
    }
}

/// iOS 首页会话列表行排版尺寸（对齐 Apple「信息」列表舒展比例）
enum BotListRowMetrics {
    /// 首页会话列表头像直径（对齐 Apple「信息」列表大圆头像比例）
    static let avatarSize: CGFloat = 48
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
    /// 头像与右侧正文之间的水平间距（分隔线起端随之对齐到 16 + 48 + 12 = 76pt 正文左缘）
    static let avatarTextSpacing: CGFloat = 12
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
    /// 搜索结果分组小头像里 emoji 字号占直径的比例（比列表大头像更收敛，避免 emoji 显得撑满圆圈）
    static let searchAvatarEmojiScale: CGFloat = 0.44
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
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineSpacing(BotListRowMetrics.subtitleLineSpacing)
                            .lineLimit(BotListRowMetrics.previewLineLimit, reservesSpace: true)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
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
