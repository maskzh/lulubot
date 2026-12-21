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

/// 主窗口左侧头像栏（挂在 NSSplitViewController 的侧栏项里）：多服会话混排、新建菜单、删除确认与新建群聊
struct ChatRailPane: View {
    @Bindable var state: AppState
    let actions: ChatWindowActions

    @State private var pendingDeleteBot: PendingBotDelete?
    @State private var pendingDeleteGroup: PendingGroupDelete?
    @State private var newGroupRequest: NewGroupRequest?
    @State private var isNewBotMenuPresented = false
    @State private var newBotMenuAnchor = NativeMenuAnchorBox()

    private struct PendingBotDelete: Identifiable {
        let bot: Bot
        let ref: ConversationRef
        let connection: MacConnection
        var id: String { ref.compositeKey }
    }

    private struct PendingGroupDelete: Identifiable {
        let group: BotGroup
        let ref: ConversationRef
        let connection: MacConnection
        var id: String { ref.compositeKey }
    }

    private struct NewGroupRequest: Identifiable {
        let id: String
        let connection: MacConnection
        let bots: [Bot]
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
            onRequestDeleteGroup: { group, ref, connection in
                pendingDeleteGroup = PendingGroupDelete(group: group, ref: ref, connection: connection)
            },
            onShowShortcuts: { state.shortcutsToggleRevision += 1 },
            onOpenSettings: actions.onOpenSettings
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 与 macOS 27 系统应用一致：侧栏铺满整高、用系统侧栏材质（浅色 / 深色自动适配），靠底色与内容区区分，不画分隔线
        .background { SidebarMaterial().ignoresSafeArea() }
        .sheet(item: $newGroupRequest) { request in
            NewGroupSheet(
                bots: request.bots,
                onCreate: { draft in
                    newGroupRequest = nil
                    state.createGroup(draft, on: request.connection)
                },
                onCancel: { newGroupRequest = nil }
            )
        }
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
            Text(L("可仅移除记录（保留工作目录与长期记忆），或连同托管工作目录和专属长期记忆一并永久清理。", "Remove only the Bot entry (keeping its workspace and memory), or permanently delete its managed workspace and dedicated long-term memory as well."))
        }
        .confirmationDialog(
            L("删除群聊「\(pendingDeleteGroup?.group.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.group.name ?? "")\"?"),
            isPresented: Binding(get: { pendingDeleteGroup != nil }, set: { if !$0 { pendingDeleteGroup = nil } }),
            presenting: pendingDeleteGroup
        ) { pending in
            Button(L("删除", "Delete"), role: .destructive) {
                state.deleteGroup(pending.group, on: pending.connection)
                actions.onBotDeleted(pending.ref)
                pendingDeleteGroup = nil
            }
        } message: { _ in
            Text(L("群聊记录会一并删除，成员 Bot 不受影响。", "The group's messages are deleted too; member Bots are not affected."))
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

    /// 新建菜单：单服直接列 Agent 与新建群聊；多服按服务器分组展示
    private func newBotMenuModel() -> MenuModel {
        let connections = state.sortedConnections
        if connections.count <= 1, let connection = connections.first {
            return singleServerCreateMenu(for: connection)
        }
        var groups: [MenuElement] = []
        for connection in connections {
            let mirror = connection.session.mirror
            let agents = creatableAgents(on: connection)
            let canCreateGroup = mirror.bots.count >= BotGroup.minMembers
            guard connection.isConnected, !agents.isEmpty || canCreateGroup else { continue }
            var items: [MenuElement] = agents.map { agent in
                .action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                    state.createBot(agent: agent, on: connection)
                }
            }
            if canCreateGroup {
                items.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
                    newGroupRequest = NewGroupRequest(id: connection.id, connection: connection, bots: mirror.bots)
                })
            }
            groups.append(.group(title: state.serverTitle(for: connection.id), items))
        }
        return MenuModel(elements: groups)
    }

    private func singleServerCreateMenu(for connection: MacConnection) -> MenuModel {
        var elements: [MenuElement] = []
        let agents = creatableAgents(on: connection)
        if agents.isEmpty {
            elements.append(.action(title: L("未检测到可用 Agent", "No installed Agents found"), isEnabled: false) {})
        } else {
            for agent in agents {
                elements.append(.action(title: agent.name, icon: .assetImage(AgentBrandIcon.imageName(for: agent))) {
                    state.createBot(agent: agent, on: connection)
                })
            }
        }
        if connection.session.mirror.bots.count >= BotGroup.minMembers {
            elements.append(.separator)
            elements.append(.action(title: L("新建群聊", "New Group"), icon: .systemImage("person.2")) {
                newGroupRequest = NewGroupRequest(id: connection.id, connection: connection, bots: connection.session.mirror.bots)
            })
        }
        return MenuModel(title: L("新建 Bot", "New Bot"), elements: [.group(title: L("新建 Bot", "New Bot"), elements)])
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
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var pendingDeleteGroup: BotGroup?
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
                pendingDeleteBot: $pendingDeleteBot,
                pendingDeleteGroup: $pendingDeleteGroup
            ))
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
                    sessionCapsule(target)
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

    private func sessionCapsule(_ target: ChatTarget) -> some View {
        let connection = context.connection
        let mirror = connection?.session.mirror
        return Button { isBotInfoPresented.toggle() } label: {
            Group {
                switch target {
                case .bot(let bot):
                    if let connection, let mirror {
                        BotSessionHeader(
                            bot: bot,
                            status: mirror.status(of: bot),
                            agent: mirror.agent(for: bot),
                            modelSummary: mirror.modelSummary(for: bot),
                            enabledScheduleCount: state.enabledScheduleCount(for: bot, on: connection),
                            scheduleAlertLevel: state.scheduleAlertLevel(for: bot, on: connection),
                            scheduleAlertSummary: state.scheduleAlertSummary(for: bot, on: connection)
                        )
                    }
                case .group(let group):
                    if let connection, let mirror {
                        GroupSessionHeader(
                            group: group,
                            members: mirror.members(of: group),
                            busyCount: mirror.busyMembers(of: group).count
                        )
                    }
                }
            }
            .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
            .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
            .frame(height: WindowLayout.controlHeight)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $isBotInfoPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            if let connection {
                switch target {
                case .bot(let bot):
                    BotInfoPopover(
                        botId: bot.id,
                        connection: connection,
                        state: state,
                        onRequestMakeLead: { target in
                            isBotInfoPresented = false
                            pendingMakeLeadBot = target
                        },
                        onRequestDelete: { target in
                            isBotInfoPresented = false
                            pendingDeleteBot = target
                        }
                    )
                case .group(let group):
                    GroupInfoPopover(groupId: group.id, connection: connection, state: state)
                }
            }
        }
        .nativeContextActions {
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
            if let bot = target.bot, let connection {
                switch state.sessionTerminalEntry(for: connection) {
                case .rex:
                    elements.append(.action(title: L("在 Rex 中打开会话", "Open Session in Rex"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                        state.openInRex(for: bot, connection: connection)
                    })
                case .terminal:
                    elements.append(.action(title: L("在终端中打开会话", "Open Session in Terminal"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                        state.openAttachInTerminal(for: bot, connection: connection)
                    })
                }
            }
            return MenuModel(elements: elements)
        }
    }

    @ViewBuilder
    private var trailingControls: some View {
        if context.isStandalone, let onTogglePin = actions.onTogglePin {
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

    /// 在「更多」按钮处弹出原生菜单（⌘K 与点按共用）
    private func presentMoreMenu() {
        guard let target = context.target, let ref = context.ref else { return }
        NativeMenuPresenter.present(moreMenuModel(for: target, ref: ref), from: moreMenuAnchor, placement: .belowTrailing)
    }

    /// 更多菜单：窗口入口、终端 / Rex、新话题、生成内容；群聊另有删除
    private func moreMenuModel(for target: ChatTarget, ref: ConversationRef) -> MenuModel {
        let openModifiers: MenuKeyModifiers = [.command, .option]
        let connection = context.connection
        let mirror = connection?.session.mirror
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

        switch target {
        case .bot(let bot):
            switch state.sessionTerminalEntry(for: connection) {
            case .rex:
                elements.append(.action(
                    title: L("在 Rex 中打开会话", "Open in Rex"),
                    icon: .systemImage(SessionTerminalEntry.symbolName),
                    keyEquivalent: "t",
                    keyEquivalentModifiers: openModifiers
                ) {
                    state.openInRex(for: bot, connection: connection)
                })
            case .terminal:
                elements.append(.action(
                    title: L("在终端中打开会话", "Open in Terminal"),
                    icon: .systemImage(SessionTerminalEntry.symbolName),
                    keyEquivalent: "t",
                    keyEquivalentModifiers: openModifiers
                ) {
                    state.openAttachInTerminal(for: bot, connection: connection)
                })
            }
            elements.append(.action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble"),
                isEnabled: mirror?.canStartNewTopic(bot) ?? false,
                keyEquivalent: "n",
                keyEquivalentModifiers: openModifiers
            ) {
                state.resetBotContext(bot, on: connection)
            })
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
        case .group(let group):
            elements.append(.separator)
            elements.append(.action(
                title: L("删除群聊", "Delete Group"),
                icon: .systemImage("trash"),
                role: .destructive
            ) {
                pendingDeleteGroup = group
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
    @Binding var pendingDeleteGroup: BotGroup?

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
                Text(L("可仅移除记录（保留工作目录与长期记忆），或连同托管工作目录和专属长期记忆一并永久清理。", "Remove only the Bot entry (keeping its workspace and memory), or permanently delete its managed workspace and dedicated long-term memory as well."))
            }
            .confirmationDialog(
                L("删除群聊「\(pendingDeleteGroup?.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.name ?? "")\"?"),
                isPresented: Binding(get: { pendingDeleteGroup != nil }, set: { if !$0 { pendingDeleteGroup = nil } }),
                presenting: pendingDeleteGroup
            ) { group in
                Button(L("删除", "Delete"), role: .destructive) {
                    if let connection { state.deleteGroup(group, on: connection) }
                    if let ref { onDeleted(ref) }
                    pendingDeleteGroup = nil
                }
            } message: { _ in
                Text(L("群聊记录会一并删除，成员 Bot 不受影响。", "The group's messages are deleted too; member Bots are not affected."))
            }
    }
}
