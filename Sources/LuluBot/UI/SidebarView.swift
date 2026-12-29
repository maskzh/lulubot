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
    /// 正在新建项目的服务器连接（驱动新建项目 sheet）
    @State private var newProjectConnection: MacConnection?
    /// 表格行弹窗状态宿主：托管在父视图，避免滚动复用表格 cell 时丢状态
    @State private var sidebarDialogs = SidebarDialogsModel()
    /// 项目树折叠状态宿主（已归档分区与项目展开）
    @State private var sidebarTreeState = SidebarTreeStateModel()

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
        let newProjectPresented = Binding(
            get: { newProjectConnection != nil },
            set: { if !$0 { newProjectConnection = nil } }
        )
        VStack(spacing: 0) {
            SidebarHeader(
                state: state,
                newMenuAnchor: newMenuAnchor,
                onNewAction: { presentNewMenu() }
            )
            SidebarSearchBar(
                search: state.homeSearch,
                placeholder: L("搜索", "Search"),
                focusToken: state.sidebarSearchFocusRevision
            )
            content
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
        .macSheet(isPresented: newProjectPresented, sizing: .compact) { size in
            if let connection = newProjectConnection {
                // 短表单按内容自然高度渲染，超出上限时在滚动容器内封顶滚动
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(L("新建项目", "New Project"))
                            .font(.title3.weight(.semibold))
                            .padding(.horizontal, DS.Spacing.section)
                            .padding(.top, DS.Spacing.section)
                        ProjectCreateForm(
                            session: connection.session,
                            onSubmit: { name, dir, leadId in
                                guard let project = await connection.session.createProject(
                                    name: name, dir: dir, leadBotId: leadId
                                ) else { return false }
                                newProjectConnection = nil
                                state.openProjectInMain(ProjectHomeRef(serverId: connection.id, projectId: project.id))
                                return true
                            },
                            onCancel: { newProjectConnection = nil }
                        )
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxHeight: size.height, alignment: .top)
            }
        }
        .macSheet(isPresented: projectInfoPresented, sizing: .form) { size in
            if let home = sidebarDialogs.projectInfoHome,
               let connection = state.pool.connection(for: home.serverId) {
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

    /// 项目信息 Sheet 是否呈现
    private var projectInfoPresented: Binding<Bool> {
        Binding(
            get: { sidebarDialogs.projectInfoHome != nil },
            set: { if !$0 { sidebarDialogs.projectInfoHome = nil } }
        )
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
                onRequestDeleteBot: { bot, ref, connection in
                    pendingDeleteBot = SidebarPendingBotDelete(bot: bot, ref: ref, connection: connection)
                }
            )
        } else {
            SidebarArtifactFilterList(state: state)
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

/// 侧栏顶部：红绿灯同行右侧的上下文「+」新建按钮 + 三段入口切换器（置于红绿灯下方）
private struct SidebarHeader: View {
    @Bindable var state: AppState
    let newMenuAnchor: NativeMenuAnchorBox
    let onNewAction: () -> Void

    private var section: MainSection { state.mainNavigation.section }

    private var createLabel: String {
        switch section {
        case .chats: return L("新建 Bot", "New Bot")
        case .projects: return L("新建项目", "New Project")
        case .artifacts: return L("新建", "New")
        }
    }

    var body: some View {
        VStack(spacing: DS.Spacing.md) {
            // 顶部与红绿灯同行：左侧留出红绿灯安全区，右侧放上下文新建按钮
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if section != .artifacts {
                    Button(action: onNewAction) {
                        Image(systemName: "plus")
                            .font(.system(size: DS.FontSize.lg, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .nativeMenuAnchor(newMenuAnchor)
                    .accessibilityLabel(createLabel)
                    .help(createLabel)
                }
            }
            .frame(height: WindowLayout.controlHeight)
            .padding(.top, WindowLayout.edgeVerticalInset)
            SidebarSectionSwitcher(state: state)
        }
        .padding(.horizontal, SidebarMetrics.horizontalPadding)
        .padding(.bottom, DS.Spacing.md)
    }
}

/// 侧栏搜索框宿主：绑定共享搜索模型并放在分段切换器下方
private struct SidebarSearchBar: View {
    @Bindable var search: HomeSearchModel<ConversationModels>
    let placeholder: String
    let focusToken: Int

    var body: some View {
        SidebarSearchField(text: $search.query, placeholder: placeholder, focusToken: focusToken)
            .frame(height: SidebarMetrics.searchFieldHeight)
            .padding(.horizontal, SidebarMetrics.horizontalPadding)
            .padding(.bottom, DS.Spacing.md)
    }
}
