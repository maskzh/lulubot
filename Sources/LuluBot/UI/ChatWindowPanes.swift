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
    /// 当前窗口的跨服会话引用
    var ref: ConversationRef? {
        if let standaloneRef { return standaloneRef }
        return state.selectedConversationRef
    }
    /// 当前窗口所属服务器连接
    var connection: MacConnection? { state.connection(for: ref) }
    /// 当前窗口所属连接的远程文件管理器
    var remoteFiles: RemoteFiles { connection?.session.remoteFiles ?? state.fallbackRemoteFiles }
    var target: ChatTarget? {
        guard let ref, let mirror = connection?.session.mirror else { return nil }
        return mirror.target(for: ref.conversationId)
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
                        leadCandidates: state.projectLeadCandidates(on: connection),
                        defaultLeadId: state.defaultProjectLeadId(on: connection),
                        onSubmit: { name, dir, leadId in
                            await state.createProjectAndOpen(name: name, dir: dir, leadBotId: leadId, on: connection)
                        },
                        onCreated: { _ in newProjectConnection = nil },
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

    /// 新建菜单：新建项目 + 新建 Bot（单服直接列 Agent；多服按服务器分组展示，与 iOS 共用构造逻辑）
    private func newBotMenuModel() -> MenuModel {
        let connections = state.sortedConnections
        let projectElements: [MenuElement]
        if connections.count > 1 {
            let items = connections.map { connection in
                MenuElement.action(title: state.serverTitle(for: connection.id), icon: .systemImage(state.serverIcon(for: connection.id).symbolName)) {
                    newProjectConnection = connection
                }
            }
            projectElements = [.submenu(title: L("新建项目", "New Project"), icon: .systemImage("folder.badge.plus"), elements: items)]
        } else if let connection = connections.first {
            projectElements = [.action(title: L("新建项目", "New Project"), icon: .systemImage("folder.badge.plus")) {
                newProjectConnection = connection
            }]
        } else {
            projectElements = []
        }
        let servers = connections.map { connection in
            ServerCreateMenuServer(
                id: connection.id,
                title: state.serverTitle(for: connection.id),
                agents: creatableAgents(on: connection),
                isConnected: connection.isConnected,
                onSelectAgent: { agent in
                    state.createBot(agent: agent, on: connection)
                }
            )
        }
        let botMenu = ServerCreateMenu.model(servers: servers, showsEmptyAgentHintInSingleServer: true)
        var elements: [MenuElement] = []
        if !projectElements.isEmpty {
            elements.append(.group(title: L("项目", "Project"), projectElements))
            if !botMenu.elements.isEmpty { elements.append(.separator) }
        }
        elements.append(contentsOf: botMenu.elements)
        return MenuModel(elements: elements)
    }
}

// MARK: - 顶栏

/// 对话区顶栏（盖在标题栏一行）：会话胶囊、Bot 信息、权限提示、置顶与 ⌘K 更多菜单，以及会话级确认框
struct ChatTopBarPane: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    @State private var isBotInfoPresented = false
    @State private var isShortcutsPresented = false
    @State private var moreMenuAnchor = NativeMenuAnchorBox()
    @State private var threadMenuAnchor = NativeMenuAnchorBox()
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var pendingRenameThread: BotThread?
    @State private var renameThreadTitle = ""
    /// 项目聊天顶栏的成员与话题浮层
    @State private var isProjectMembersPresented = false
    /// 项目聊天顶栏的进展清单浮层
    @State private var isProjectProgressPresented = false
    /// 项目聊天顶栏的项目信息浮层
    @State private var isProjectInfoPresented = false
    /// 归档预检结果（非空时弹出两段式确认弹窗）
    @State private var pendingProjectArchive: ProjectArchivePrecheck?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 独立窗口顶栏玻璃胶囊里「置顶」「更多」两个按钮的宽度
    private static let pillButtonWidth: CGFloat = 34

    /// 顶栏总高度：上边距 + 胶囊高度（与 unified 标题栏同高）
    static var height: CGFloat { WindowLayout.edgeVerticalInset + WindowLayout.controlHeight }

    var body: some View {
        let _ = state.clientPreferences.language
        return baseView
            .sheet(isPresented: $isShortcutsPresented) {
                ShortcutsReferenceSheet(
                    quickEntryDisplay: state.quickEntryHotKey?.display ?? L("未设置", "Not Set"),
                    rexInstalled: state.isRexInstalled,
                    onClose: { isShortcutsPresented = false }
                )
            }
            .modifier(TopBarDialogsModifier(
                state: state,
                connection: context.connection,
                ref: context.ref,
                onDeleted: actions.onBotDeleted,
                pendingMakeLeadBot: $pendingMakeLeadBot,
                pendingDeleteBot: $pendingDeleteBot
            ))
            .alert(
                L("重命名话题", "Rename Topic"),
                isPresented: Binding(
                    get: { pendingRenameThread != nil },
                    set: { if !$0 { pendingRenameThread = nil } }
                ),
                presenting: pendingRenameThread
            ) { thread in
                TextField(L("话题名称", "Topic Name"), text: $renameThreadTitle)
                Button(L("取消", "Cancel"), role: .cancel) { pendingRenameThread = nil }
                Button(L("确定", "OK")) {
                    if let connection = context.connection {
                        state.renameThread(thread, to: renameThreadTitle, on: connection)
                    }
                    pendingRenameThread = nil
                }
            }
            .alert(
                pendingProjectArchive.map { ProjectArchivePrompt.title(for: $0.project) } ?? L("归档项目？", "Archive Project?"),
                isPresented: Binding(
                    get: { pendingProjectArchive != nil },
                    set: { if !$0 { pendingProjectArchive = nil } }
                ),
                presenting: pendingProjectArchive
            ) { precheck in
                Button(ProjectArchivePrompt.confirmTitle, role: .destructive) {
                    pendingProjectArchive = nil
                    guard let connection = context.connection else { return }
                    Task { @MainActor in
                        _ = await connection.session.confirmArchiveProject(projectId: precheck.project.id)
                    }
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingProjectArchive = nil }
            } message: { precheck in
                Text(ProjectArchivePrompt.message(for: precheck))
            }
            .task { await state.refreshBotStates(on: context.connection) }
    }

    private var baseView: some View {
        let target = context.target
        return bar(target: target)
            .padding(.top, WindowLayout.edgeVerticalInset)
            .padding(.horizontal, WindowLayout.edgeHorizontalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .environment(\.remoteFiles, context.remoteFiles)
            .onChange(of: context.moreMenuToggle) { _, _ in presentMoreMenu() }
            .onChange(of: context.shortcutsToggle) { _, _ in isShortcutsPresented.toggle() }
            .onChange(of: context.botInfoToggle) { _, _ in isBotInfoPresented.toggle() }
    }

    /// 顶部浮动 Liquid Glass 操作栏：共用 GlassEffectContainer 合并玻璃采样，与底部输入框严格等距等高
    private func bar(target: ChatTarget?) -> some View {
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                if let target {
                    if let connection = context.connection,
                       let project = connection.session.mirror.project(for: target.thread) {
                        projectCenterControls(target: target, project: project, connection: connection)
                    } else {
                        sessionCapsule(target)
                    }
                }
                HStack(spacing: DS.Spacing.md) {
                    Spacer(minLength: 0)
                    if !state.missingPermissions.isEmpty {
                        Button(action: actions.onShowPermissions) {
                            Image(systemName: "exclamationmark.triangle")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.orange)
                                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .accessibilityLabel(L("缺少系统权限", "Missing Permissions"))
                        .help(L("缺少系统权限", "Missing Permissions"))
                    }
                    trailingControls
                }
            }
        }
    }

    /// 项目聊天顶栏中部：项目名 + 「成员 · 话题」胶囊，以及轻量进展胶囊
    @ViewBuilder
    private func projectCenterControls(target: ChatTarget, project: Project, connection: MacConnection) -> some View {
        let mirror = connection.session.mirror
        let isReadOnly = project.status == .archived
        HStack(spacing: DS.Spacing.md) {
            Button {
                isProjectMembersPresented.toggle()
            } label: {
                ProjectHeaderCapsule(
                    project: project,
                    bot: target.bot,
                    thread: target.thread,
                    isReadOnly: isReadOnly
                )
                .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
                .padding(.trailing, DS.Control.sessionHeaderLeadingPadding)
                .frame(height: WindowLayout.controlHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .popover(isPresented: $isProjectMembersPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                ProjectMemberTopicsView(
                    mirror: mirror,
                    project: project,
                    currentThreadId: target.thread.id,
                    isReadOnly: isReadOnly,
                    onSelectThread: { threadId in
                        isProjectMembersPresented = false
                        state.selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
                    },
                    onOpenDefault: { bot in
                        isProjectMembersPresented = false
                        state.openMemberDefaultTopic(for: bot, in: project, on: connection)
                    },
                    onNewTopic: { bot in
                        isProjectMembersPresented = false
                        state.startProjectTopic(for: bot, in: project, on: connection)
                    }
                )
                .frame(width: DS.Layout.popoverWidth)
                .frame(maxHeight: DS.Layout.popoverMaxHeight)
            }
            .nativeContextActions { contextActions(for: target, connection: connection) }

            Button {
                isProjectProgressPresented.toggle()
            } label: {
                ProjectProgressBadge(counts: mirror.projectProgressCounts(for: project))
                    .padding(.horizontal, DS.Spacing.xl)
                    .frame(height: WindowLayout.controlHeight)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .capsule)
            .popover(isPresented: $isProjectProgressPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                ProjectProgressListView(mirror: mirror, project: project) { threadId in
                    isProjectProgressPresented = false
                    state.selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
                }
                .frame(width: DS.Layout.popoverWidth)
                .frame(maxHeight: DS.Layout.popoverMaxHeight)
            }
            .accessibilityLabel(L("查看进展", "View Progress"))
            .help(L("查看进展", "View Progress"))
        }
    }

    /// 项目信息 ⋯ 按钮：点开项目信息 popover（只读目录、成员邀请 / 移除、归档入口）
    @ViewBuilder
    private func projectInfoButton(project: Project, connection: MacConnection) -> some View {
        Button {
            isProjectInfoPresented.toggle()
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .popover(isPresented: $isProjectInfoPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            ProjectInfoView(session: connection.session, project: project) {
                isProjectInfoPresented = false
                requestProjectArchive(project, connection: connection)
            }
            .frame(width: DS.Layout.popoverWidth)
                .frame(maxHeight: DS.Layout.popoverMaxHeight)
        }
        .accessibilityLabel(L("项目信息", "Project Info"))
        .help(L("项目信息", "Project Info"))
    }

    /// 先做归档预检，拿到阻塞项与确认标记后再弹确认框
    private func requestProjectArchive(_ project: Project, connection: MacConnection) {
        Task { @MainActor in
            guard let precheck = await connection.session.precheckArchiveProject(projectId: project.id) else { return }
            guard !precheck.archived else { return }
            pendingProjectArchive = precheck
        }
    }

    private func sessionCapsule(_ target: ChatTarget) -> some View {
        let connection = context.connection
        let mirror = connection?.session.mirror
        return HStack(spacing: 0) {
            Button { isBotInfoPresented.toggle() } label: {
                if let connection, let mirror {
                    BotSessionHeader(
                        bot: target.bot,
                        status: mirror.status(of: target.thread, bot: target.bot),
                        agent: mirror.agent(for: target.bot),
                        threadTitle: target.thread.isDefault ? nil : target.thread.title,
                        modelSummary: mirror.modelSummary(for: target.bot),
                        enabledScheduleCount: state.enabledScheduleCount(for: target.bot, on: connection),
                        scheduleAlertLevel: state.scheduleAlertLevel(for: target.bot, on: connection),
                        scheduleAlertSummary: state.scheduleAlertSummary(for: target.bot, on: connection)
                    )
                    .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
                    .frame(height: WindowLayout.controlHeight)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)

            if let connection {
                Button {
                    presentThreadMenu(for: target, connection: connection)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .frame(width: Self.topicButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .nativeMenuAnchor(threadMenuAnchor)
                .accessibilityLabel(L("切换话题", "Switch Topic"))
                .help(L("切换话题", "Switch Topic"))

                Button {
                    state.startNewTopic(for: target.bot, from: target.thread.id, on: connection)
                } label: {
                    Image(systemName: "plus.bubble")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: Self.topicButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("新话题", "New Topic"))
                .help(L("新话题 (⌥⌘N)", "New Topic (⌥⌘N)"))
                .padding(.trailing, DS.Spacing.xs)
            }
        }
        .frame(height: WindowLayout.controlHeight)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $isBotInfoPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            if let connection {
                BotInfoPopover(
                    botId: target.bot.id,
                    connection: connection,
                    state: state,
                    onRequestMakeLead: { bot in
                        isBotInfoPresented = false
                        pendingMakeLeadBot = bot
                    },
                    onRequestDelete: { bot in
                        isBotInfoPresented = false
                        pendingDeleteBot = bot
                    }
                )
            }
        }
        .nativeContextActions { contextActions(for: target, connection: connection) }
    }

    /// 顶栏会话 / 项目胶囊的右键菜单：新窗口、终端 / Rex 入口
    private func contextActions(for target: ChatTarget, connection: MacConnection?) -> MenuModel {
        var elements: [MenuElement] = []
        if let onOpenWindow = actions.onOpenWindow, let ref = context.ref {
            elements.append(.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(ref)
            })
        }
        if let onFocusInMainWindow = actions.onFocusInMainWindow, let ref = context.ref {
            elements.append(.action(title: L("在主窗口中打开", "Open in Main Window"), icon: .systemImage("macwindow")) {
                onFocusInMainWindow(ref)
            })
        }
        if let connection {
            switch state.sessionTerminalEntry(for: connection) {
            case .rex:
                elements.append(.action(title: L("在 Rex 中打开会话", "Open Session in Rex"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openInRex(for: target.thread, owner: target.bot, connection: connection)
                })
            case .terminal:
                elements.append(.action(title: L("在终端中打开会话", "Open Session in Terminal"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openAttachInTerminal(for: target.thread, owner: target.bot, connection: connection)
                })
            }
        }
        return MenuModel(elements: elements)
    }

    /// 顶栏会话胶囊里话题切换 / 新话题两个小按钮的宽度
    private static let topicButtonWidth: CGFloat = 26

    /// 在话题切换按钮处弹出当前 Bot 的开放话题菜单
    private func presentThreadMenu(for target: ChatTarget, connection: MacConnection) {
        let mirror = connection.session.mirror
        let model = ThreadSwitcherMenu.model(
            items: mirror.switchItems(for: target.bot),
            currentThreadId: target.thread.id,
            onSelect: { thread in
                state.selectConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
            },
            onNewTopic: {
                state.startNewTopic(for: target.bot, from: target.thread.id, on: connection)
            },
            onRenameCurrent: {
                renameThreadTitle = target.thread.title
                pendingRenameThread = target.thread
            },
            onCloseCurrent: {
                if isBotInfoPresented { isBotInfoPresented = false }
                state.closeThread(target.thread, on: connection)
            }
        )
        NativeMenuPresenter.present(model, from: threadMenuAnchor, placement: .belowTrailing)
    }

    @ViewBuilder
    private var trailingControls: some View {
        if let target = context.target,
           let connection = context.connection,
           let project = connection.session.mirror.project(for: target.thread) {
            projectInfoButton(project: project, connection: connection)
        } else if context.isStandalone, let onTogglePin = actions.onTogglePin {
            let isPinned = context.isPinned
            HStack(spacing: DS.Spacing.xxs) {
                Button(action: onTogglePin) {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.callout.weight(.medium))
                        .rotationEffect(.degrees(45))
                        .foregroundStyle(isPinned ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                        .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: isPinned)
                        .frame(width: Self.pillButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isPinned ? L("取消置顶", "Unpin Window") : L("置于最前", "Pin on Top"))
                .help(isPinned ? L("取消置顶 (⌥⌘P)", "Unpin Window (⌥⌘P)") : L("置于最前 (⌥⌘P)", "Pin on Top (⌥⌘P)"))

                Button { presentMoreMenu() } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: Self.pillButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .nativeMenuAnchor(moreMenuAnchor)
                .accessibilityLabel(L("更多", "More"))
                .help(L("更多 (⌘K)", "More (⌘K)"))
            }
            .padding(.horizontal, DS.Spacing.xs)
            .frame(height: WindowLayout.controlHeight)
            .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            Button { presentMoreMenu() } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .nativeMenuAnchor(moreMenuAnchor)
            .accessibilityLabel(L("更多", "More"))
            .help(L("更多 (⌘K)", "More (⌘K)"))
        }
    }

    /// 在「更多」按钮处弹出原生菜单（⌘K 与点按共用）；项目话题下改为打开项目信息 popover
    private func presentMoreMenu() {
        guard let target = context.target, let ref = context.ref else { return }
        if let connection = context.connection, connection.session.mirror.project(for: target.thread) != nil {
            isProjectInfoPresented.toggle()
            return
        }
        NativeMenuPresenter.present(moreMenuModel(for: target, ref: ref), from: moreMenuAnchor, placement: .belowTrailing)
    }

    /// 更多菜单：窗口入口、终端 / Rex、新话题与生成内容
    private func moreMenuModel(for target: ChatTarget, ref: ConversationRef) -> MenuModel {
        let openModifiers: MenuKeyModifiers = [.command, .option]
        let connection = context.connection
        var elements: [MenuElement] = []
        if context.isStandalone {
            elements.append(.action(
                title: L("在主窗口中打开", "Open in Main Window"),
                icon: .systemImage("macwindow"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers
            ) {
                actions.onFocusInMainWindow?(ref)
            })
        } else {
            elements.append(.action(
                title: L("在新窗口中打开", "Open in New Window"),
                icon: .systemImage("macwindow.badge.plus"),
                keyEquivalent: "o",
                keyEquivalentModifiers: openModifiers
            ) {
                actions.onOpenWindow?(ref)
            })
        }

        let bot = target.bot
        switch state.sessionTerminalEntry(for: connection) {
        case .rex:
            elements.append(.action(
                title: L("在 Rex 中打开会话", "Open in Rex"),
                icon: .systemImage(SessionTerminalEntry.symbolName),
                keyEquivalent: "t",
                keyEquivalentModifiers: openModifiers
            ) {
                state.openInRex(for: target.thread, owner: bot, connection: connection)
            })
        case .terminal:
            elements.append(.action(
                title: L("在终端中打开会话", "Open in Terminal"),
                icon: .systemImage(SessionTerminalEntry.symbolName),
                keyEquivalent: "t",
                keyEquivalentModifiers: openModifiers
            ) {
                state.openAttachInTerminal(for: target.thread, owner: bot, connection: connection)
            })
        }
        elements.append(.action(
            title: L("开启新话题", "New Topic"),
            icon: .systemImage("plus.bubble"),
            keyEquivalent: "n",
            keyEquivalentModifiers: openModifiers
        ) {
            state.startNewTopic(for: bot, from: target.thread.id, on: connection)
        })
        if target.thread.isDefault {
            elements.append(.action(
                title: L("清空上下文", "Clear Context"),
                icon: .systemImage("arrow.counterclockwise")
            ) {
                state.resetBotContext(bot, on: connection)
            })
        }
        if let connection {
            elements.append(.action(
                title: L("查看生成内容", "View Generated Content"),
                icon: .systemImage("square.grid.2x2")
            ) {
                GeneratedContentWindowController.shared.open(
                    state: state,
                    filter: GeneratedContentBotFilter(serverId: connection.id, botId: bot.id, botName: bot.name)
                )
            })
        }
        return MenuModel(elements: elements)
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

/// 顶栏的 Lead / 删除确认对话框（拆分出来避免 SwiftUI 超长表达式类型检查超时）
private struct TopBarDialogsModifier: ViewModifier {
    @Bindable var state: AppState
    let connection: MacConnection?
    let ref: ConversationRef?
    let onDeleted: (ConversationRef) -> Void
    @Binding var pendingMakeLeadBot: Bot?
    @Binding var pendingDeleteBot: Bot?

    func body(content: Content) -> some View {
        content
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为 Lead？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(get: { pendingMakeLeadBot != nil }, set: { if !$0 { pendingMakeLeadBot = nil } }),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为 Lead", "Set as Lead")) {
                    state.makeLead(target, on: connection)
                    pendingMakeLeadBot = nil
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingMakeLeadBot = nil }
            } message: { target in
                Text(L("当前 Lead 会转为普通成员，由「\(target.name)」接任 Lead。", "The current Lead will become a regular member, and \"\(target.name)\" will become the new Lead."))
            }
            .confirmationDialog(
                L("删除「\(pendingDeleteBot?.name ?? "")」？", "Delete \"\(pendingDeleteBot?.name ?? "")\"?"),
                isPresented: Binding(get: { pendingDeleteBot != nil }, set: { if !$0 { pendingDeleteBot = nil } }),
                presenting: pendingDeleteBot
            ) { target in
                Button(L("仅删除记录", "Remove Bot Only"), role: .destructive) {
                    state.deleteBot(target, purgeData: false, on: connection)
                    if let ref { onDeleted(ref) }
                    pendingDeleteBot = nil
                }
                Button(L("删除并清理目录和记忆", "Delete with Workspace & Memory"), role: .destructive) {
                    state.deleteBot(target, purgeData: true, on: connection)
                    if let ref { onDeleted(ref) }
                    pendingDeleteBot = nil
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingDeleteBot = nil }
            } message: { _ in
                Text(L("可仅移除 Bot，或一并永久删除其文件与记忆。", "Remove only the Bot, or permanently delete its files and memory too."))
            }
    }
}
