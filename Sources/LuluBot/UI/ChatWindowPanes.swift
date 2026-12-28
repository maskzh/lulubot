import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 聊天窗口的外部动作（由 AppDelegate 注入，主窗口与独立窗口各取所需）
struct ChatWindowActions {
    var onDismiss: () -> Void
    /// 主窗口：在独立窗口中打开会话
    var onOpenWindow: ((ConversationRef) -> Void)? = nil
    /// 独立窗口：回到主窗口打开会话
    var onFocusInMainWindow: ((ConversationRef) -> Void)? = nil
    var onBotDeleted: (ConversationRef) -> Void
    var onOpenSettings: () -> Void = {}
    var onShowPermissions: () -> Void
    /// 独立窗口：置顶开关
    var onTogglePin: (() -> Void)? = nil
}

/// 主窗口与独立窗口的差异：当前会话与各快捷键触发计数从哪里取
@MainActor
struct ChatWindowContext {
    let state: AppState
    /// 独立窗口固定的跨服会话引用；nil 表示主窗口（跟随侧栏选中）
    let standaloneRef: ConversationRef?

    var isStandalone: Bool { standaloneRef != nil }
    /// 当前窗口的跨服会话引用（主窗口停留在项目主页时为 nil）
    var ref: ConversationRef? {
        if let standaloneRef { return standaloneRef }
        return state.selectedConversationRef
    }
    /// 主窗口当前项目主页上下文（独立窗口没有项目主页）
    var projectHomeRef: ProjectHomeRef? {
        guard !isStandalone else { return nil }
        return state.mainProjectHome
    }
    /// 主窗口项目主页所属连接
    var projectHomeConnection: MacConnection? {
        guard let home = projectHomeRef else { return nil }
        return state.pool.connection(for: home.serverId)
    }
    /// 当前窗口所属服务器连接
    var connection: MacConnection? { state.connection(for: ref) }
    /// 当前窗口所属连接的远程文件管理器
    var remoteFiles: RemoteFiles { connection?.session.remoteFiles ?? state.fallbackRemoteFiles }
    var target: ChatTarget? {
        guard let ref, let mirror = connection?.session.mirror else { return nil }
        return mirror.target(for: ref.conversationId)
    }
    /// 主窗口项目话题聊天页是否显示返回项目主页的 ‹ 按钮
    var showsBackToProjectHome: Bool {
        !isStandalone && target?.thread.projectId != nil
    }
    private var standaloneKey: String? { standaloneRef?.compositeKey }
    var isPinned: Bool {
        guard let key = standaloneKey else { return false }
        return state.pinnedConversationKeys.contains(key)
    }
    var moreMenuToggle: Int {
        guard let key = standaloneKey else { return state.moreMenuToggleRevision }
        return state.moreMenuToggleByBot[key] ?? 0
    }
    var addMenuToggle: Int {
        guard let key = standaloneKey else { return state.addMenuToggleRevision }
        return state.addMenuToggleByBot[key] ?? 0
    }
    var shortcutsToggle: Int {
        guard let key = standaloneKey else { return state.shortcutsToggleRevision }
        return state.shortcutsToggleByBot[key] ?? 0
    }
    var botInfoToggle: Int { standaloneRef == nil ? state.botInfoToggleRevision : 0 }
}

// MARK: - 侧栏

/// 主窗口左侧头像栏（挂在 NSSplitViewController 的侧栏项里）：多服 Bot 混排、新建菜单与删除确认
struct ChatRailPane: View {
    @Bindable var state: AppState
    let actions: ChatWindowActions

    @State private var pendingDeleteBot: PendingBotDelete?
    @State private var isNewBotMenuPresented = false
    @State private var newBotMenuAnchor = NativeMenuAnchorBox()
    /// 正在新建项目的服务器连接
    @State private var newProjectConnection: MacConnection?

    private struct PendingBotDelete: Identifiable {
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
        BotRail(
            state: state,
            isNewBotMenuPresented: isNewBotMenuPresented,
            newBotMenuAnchor: newBotMenuAnchor,
            onToggleNewBotMenu: toggleNewBotMenu,
            onOpenWindow: { actions.onOpenWindow?($0) },
            onRequestDelete: { bot, ref, connection in
                pendingDeleteBot = PendingBotDelete(bot: bot, ref: ref, connection: connection)
            },
            onShowShortcuts: { state.shortcutsToggleRevision += 1 },
            onOpenSettings: actions.onOpenSettings
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 与 macOS 27 系统应用一致：侧栏铺满整高、用系统侧栏材质（浅色 / 深色自动适配），靠底色与内容区区分，不画分隔线
        .background { SidebarMaterial().ignoresSafeArea() }
        .confirmationDialog(
            L("删除「\(pendingDeleteBot?.bot.name ?? "")」？", "Delete \"\(pendingDeleteBot?.bot.name ?? "")\"?"),
            isPresented: Binding(get: { pendingDeleteBot != nil }, set: { if !$0 { pendingDeleteBot = nil } }),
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
        .sheet(isPresented: Binding(
            get: { newProjectConnection != nil },
            set: { if !$0 { newProjectConnection = nil } }
        )) {
            if let connection = newProjectConnection {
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
                            state.openProjectHome(project.id, on: connection)
                            return true
                        },
                        onCancel: { newProjectConnection = nil }
                    )
                }
                .frame(width: DS.Layout.popoverWidth)
            }
        }
    }

    /// 在「+」按钮处弹出原生新建菜单：先渲染按钮的旋转形态，再进入菜单跟踪
    private func toggleNewBotMenu() {
        guard !isNewBotMenuPresented else { return }
        isNewBotMenuPresented = true
        DispatchQueue.main.asyncAfter(deadline: .now() + NativeMenuPresenter.animationLeadTime) {
            NativeMenuPresenter.present(newBotMenuModel(), from: newBotMenuAnchor, placement: .trailingTop)
            isNewBotMenuPresented = false
        }
    }

    /// 某连接上可用于新建 Bot 的 Agent 列表（本机用登录 shell 探测结果，远程用 server 报告的已安装集合）
    private func creatableAgents(on connection: MacConnection) -> [ExternalAgent] {
        if connection.id == ServerIdentifier.local { return installedAgents }
        return connection.session.mirror.creatableAgents
    }

    /// 新建菜单：新建项目 + 新建 Bot（单服直接列出，多服按服务器分组，与 iOS 共用构造逻辑）
    private func newBotMenuModel() -> MenuModel {
        let servers = state.sortedConnections.map { connection in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: creatableAgents(on: connection),
                isConnected: connection.isConnected,
                onSelectAgent: { agent in state.createBot(agent: agent, on: connection) },
                onCreateProject: { newProjectConnection = connection }
            )
        }
        return ServerCreateMenu.model(servers: servers, showsEmptyAgentHintInSingleServer: true)
    }
}

/// 系统侧栏材质（与访达等系统应用的侧栏底色一致）
private struct SidebarMaterial: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        // 跟随窗口激活状态，与系统侧栏失焦时的表现一致
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
