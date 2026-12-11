import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 聊天窗口的外部动作（由 AppDelegate 注入，主窗口与独立窗口各取所需）
struct ChatWindowActions {
    var onDismiss: () -> Void
    /// 主窗口：在独立窗口中打开会话
    var onOpenWindow: ((ChatTarget) -> Void)? = nil
    /// 独立窗口：回到主窗口打开会话
    var onFocusInMainWindow: ((ChatTarget) -> Void)? = nil
    var onBotDeleted: (String) -> Void
    var onOpenSettings: () -> Void = {}
    var onShowPermissions: () -> Void
    var onRegionScreenshot: () -> Void
    /// 独立窗口：置顶开关
    var onTogglePin: (() -> Void)? = nil
}

/// 主窗口与独立窗口的差异：当前会话与各快捷键触发计数从哪里取
@MainActor
struct ChatWindowContext {
    let state: AppState
    /// 独立窗口固定的会话 id；nil 表示主窗口（跟随侧栏选中）
    let standaloneId: String?

    var isStandalone: Bool { standaloneId != nil }
    var target: ChatTarget? {
        if let standaloneId { return state.target(for: standaloneId) }
        return state.selectedTarget
    }
    var isPinned: Bool {
        guard let standaloneId else { return false }
        return state.pinnedBotIds.contains(standaloneId)
    }
    var moreMenuToggle: Int {
        guard let standaloneId else { return state.moreMenuToggleRevision }
        return state.moreMenuToggleByBot[standaloneId] ?? 0
    }
    var addMenuToggle: Int {
        guard let standaloneId else { return state.addMenuToggleRevision }
        return state.addMenuToggleByBot[standaloneId] ?? 0
    }
    var shortcutsToggle: Int {
        guard let standaloneId else { return state.shortcutsToggleRevision }
        return state.shortcutsToggleByBot[standaloneId] ?? 0
    }
    var botInfoToggle: Int { standaloneId == nil ? state.botInfoToggleRevision : 0 }
}

// MARK: - 侧栏

/// 主窗口左侧头像栏（挂在 NSSplitViewController 的侧栏项里）：会话列表、新建菜单、删除确认与新建群聊
struct ChatRailPane: View {
    @Bindable var state: AppState
    let actions: ChatWindowActions

    /// 新建菜单锚点所在的坐标空间（`BotRail` 按此上报「+」按钮位置）
    nonisolated static let coordinateSpace = "chat-rail"

    @State private var pendingDeleteBot: Bot?
    @State private var pendingDeleteGroup: BotGroup?
    @State private var isNewGroupSheetPresented = false
    @State private var isNewBotMenuPresented = false
    @State private var newBotButtonFrame: CGRect = .zero
    @State private var newBotSelectedIndex = 0
    @State private var isHoveringNewBotArea = false
    @State private var newBotMonitor = PopoverEventMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var installedAgents: [ExternalAgent] {
        state.agents.filter(state.isAgentInstalled)
    }

    /// 至少有 2 个 Bot 时显示新建群聊入口（未开启协作的 Bot 在选人列表内以禁用态呈现）
    private var canCreateGroup: Bool { state.bots.count >= BotGroup.minMembers }

    /// 新建菜单的行数：各 Agent + 可选的「新建群聊」
    private var newBotMenuRowCount: Int { installedAgents.count + (canCreateGroup ? 1 : 0) }

    var body: some View {
        let _ = state.featureSettings.language
        BotRail(
            state: state,
            isNewBotMenuPresented: isNewBotMenuPresented,
            onToggleNewBotMenu: toggleNewBotMenu,
            onNewBotButtonHover: { isHoveringNewBotArea = $0 },
            onNewBotButtonFrameChange: { newBotButtonFrame = $0 },
            onOpenWindow: { actions.onOpenWindow?($0) },
            onRequestDelete: { pendingDeleteBot = $0 },
            onRequestDeleteGroup: { pendingDeleteGroup = $0 },
            onShowShortcuts: { state.shortcutsToggleRevision += 1 },
            onOpenSettings: actions.onOpenSettings
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 与 macOS 27 系统应用一致：侧栏铺满整高、用系统侧栏材质（浅色 / 深色自动适配），靠底色与内容区区分，不画分隔线
        .background { SidebarMaterial().ignoresSafeArea() }
        .coordinateSpace(name: Self.coordinateSpace)
        // 紧贴「+」按钮右缘弹出，与其他浮动菜单同样的间距
        .anchoredPanel(isPresented: isNewBotMenuPresented, placement: .trailingTop, anchorRect: { _ in newBotButtonFrame }) {
            NewBotAgentPopover(
                agents: installedAgents,
                selectedIndex: clampedNewBotIndex,
                onHoverIndex: { newBotSelectedIndex = $0 },
                onSelect: { agent in
                    closeNewBotMenu()
                    state.createBot(agent: agent)
                },
                onNewGroup: newGroupAction
            )
            .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
            .onHover { isHoveringNewBotArea = $0 }
        }
        .onChange(of: isNewBotMenuPresented) { _, open in
            if open {
                newBotMonitor.start(
                    isHoveringPopover: { isHoveringNewBotArea },
                    onNavigate: handleNewBotNavigation,
                    onDismiss: closeNewBotMenu
                )
            } else {
                newBotMonitor.stop()
            }
        }
        .onDisappear { newBotMonitor.stop() }
        .sheet(isPresented: $isNewGroupSheetPresented) {
            NewGroupSheet(
                bots: state.bots,
                onCreate: { draft in
                    isNewGroupSheetPresented = false
                    state.createGroup(draft)
                },
                onCancel: { isNewGroupSheetPresented = false }
            )
        }
        .confirmationDialog(
            L("删除「\(pendingDeleteBot?.name ?? "")」？", "Delete \"\(pendingDeleteBot?.name ?? "")\"?"),
            isPresented: Binding(get: { pendingDeleteBot != nil }, set: { if !$0 { pendingDeleteBot = nil } }),
            presenting: pendingDeleteBot
        ) { target in
            Button(L("删除", "Delete"), role: .destructive) {
                let id = target.id
                state.deleteBot(target)
                actions.onBotDeleted(id)
                pendingDeleteBot = nil
            }
        } message: { _ in
            Text(L("仅移除 Bot 记录，本地工作目录会保留。", "Only removes the Bot entry; its local workspace directory is preserved."))
        }
        .confirmationDialog(
            L("删除群聊「\(pendingDeleteGroup?.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.name ?? "")\"?"),
            isPresented: Binding(get: { pendingDeleteGroup != nil }, set: { if !$0 { pendingDeleteGroup = nil } }),
            presenting: pendingDeleteGroup
        ) { target in
            Button(L("删除", "Delete"), role: .destructive) {
                state.deleteGroup(target)
                pendingDeleteGroup = nil
            }
        } message: { _ in
            Text(L("群聊记录会一并删除，成员 Bot 不受影响。", "The group's messages are deleted too; member Bots are not affected."))
        }
    }

    private var clampedNewBotIndex: Int {
        guard newBotMenuRowCount > 0 else { return 0 }
        return min(max(newBotSelectedIndex, 0), newBotMenuRowCount - 1)
    }

    private var newGroupAction: (() -> Void)? {
        guard canCreateGroup else { return nil }
        return { openNewGroupSheet() }
    }

    private func openNewGroupSheet() {
        closeNewBotMenu()
        isNewGroupSheetPresented = true
    }

    private func toggleNewBotMenu() {
        withAnimation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion)) {
            isNewBotMenuPresented.toggle()
            if isNewBotMenuPresented { newBotSelectedIndex = 0 }
        }
    }

    private func closeNewBotMenu() {
        withAnimation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion)) {
            isNewBotMenuPresented = false
        }
    }

    private func handleNewBotNavigation(_ nav: ListNavigationAction) -> Bool {
        let agents = installedAgents
        let count = newBotMenuRowCount
        switch nav {
        case .moveUp:
            if count > 0 { newBotSelectedIndex = (clampedNewBotIndex - 1 + count) % count }
            return true
        case .moveDown:
            if count > 0 { newBotSelectedIndex = (clampedNewBotIndex + 1) % count }
            return true
        case .confirm:
            if agents.indices.contains(clampedNewBotIndex) {
                let chosen = agents[clampedNewBotIndex]
                closeNewBotMenu()
                state.createBot(agent: chosen)
            } else if canCreateGroup, clampedNewBotIndex == agents.count {
                openNewGroupSheet()
            }
            return true
        case .cancel:
            closeNewBotMenu()
            return true
        case .expand, .collapse:
            return false
        }
    }
}

// MARK: - 顶栏

/// 对话区顶栏（盖在标题栏一行）：会话胶囊、Bot 信息、权限提示、置顶与 ⌘K 更多菜单，以及会话级确认框
struct ChatTopBarPane: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    @State private var isBotInfoPresented = false
    @State private var isMoreMenuPresented = false
    @State private var isShortcutsPresented = false
    @State private var isHoveringMoreArea = false
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var pendingDeleteGroup: BotGroup?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 独立窗口顶栏玻璃胶囊里「置顶」「更多」两个按钮的宽度
    private static let pillButtonWidth: CGFloat = 34

    /// 顶栏最右侧按钮在顶栏里的位置（更多菜单向下右对齐的锚点）
    private static func trailingControlRect(in size: CGSize) -> CGRect {
        CGRect(
            x: size.width - WindowLayout.edgeHorizontalInset - WindowLayout.controlHeight,
            y: WindowLayout.edgeVerticalInset,
            width: WindowLayout.controlHeight,
            height: WindowLayout.controlHeight
        )
    }

    /// 顶栏总高度：上边距 + 胶囊高度（与 unified 标题栏同高）
    static var height: CGFloat { WindowLayout.edgeVerticalInset + WindowLayout.controlHeight }

    var body: some View {
        let _ = state.featureSettings.language
        let target = context.target
        bar(target: target)
            .padding(.top, WindowLayout.edgeVerticalInset)
            .padding(.horizontal, WindowLayout.edgeHorizontalInset)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            // 更多菜单（⌘K）挂在玻璃容器之外：挂在容器里时，菜单的玻璃会被容器收走、画回主窗口
            .anchoredPanel(isPresented: isMoreMenuPresented && target != nil, placement: .belowTrailing, anchorRect: Self.trailingControlRect) {
                if let target {
                    QuickCommandMenuPopover(
                        state: state,
                        target: target,
                        isStandalone: context.isStandalone,
                        isHoveringAnchorArea: { isHoveringMoreArea },
                        onClose: { isMoreMenuPresented = false },
                        onOpenWindow: { target in
                            isMoreMenuPresented = false
                            actions.onOpenWindow?(target)
                        },
                        onFocusInMainWindow: { target in
                            isMoreMenuPresented = false
                            actions.onFocusInMainWindow?(target)
                        },
                        onRequestDeleteGroup: { group in
                            isMoreMenuPresented = false
                            pendingDeleteGroup = group
                        }
                    )
                    .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
                    .onHover { isHoveringMoreArea = $0 }
                }
            }
            .onChange(of: context.moreMenuToggle) { _, _ in isMoreMenuPresented.toggle() }
            .onChange(of: context.shortcutsToggle) { _, _ in
                isMoreMenuPresented = false
                isShortcutsPresented.toggle()
            }
            .onChange(of: context.botInfoToggle) { _, _ in isBotInfoPresented.toggle() }
            .sheet(isPresented: $isShortcutsPresented) {
                ShortcutsReferenceSheet(
                    quickEntryDisplay: state.quickEntryHotKey?.display ?? L("未设置", "Not Set"),
                    rexInstalled: state.isRexInstalled,
                    onClose: { isShortcutsPresented = false }
                )
            }
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为 Lead？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(get: { pendingMakeLeadBot != nil }, set: { if !$0 { pendingMakeLeadBot = nil } }),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为 Lead", "Set as Lead")) {
                    state.makeLead(target)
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
                Button(L("删除", "Delete"), role: .destructive) {
                    let id = target.id
                    state.deleteBot(target)
                    actions.onBotDeleted(id)
                    pendingDeleteBot = nil
                }
            } message: { _ in
                Text(L("只会移除 \(L10n.appName) 中的记录，工作目录仍保留在磁盘上。", "Only removes the Bot from \(L10n.appName); its workspace stays on disk."))
            }
            .confirmationDialog(
                L("删除群聊「\(pendingDeleteGroup?.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.name ?? "")\"?"),
                isPresented: Binding(get: { pendingDeleteGroup != nil }, set: { if !$0 { pendingDeleteGroup = nil } }),
                presenting: pendingDeleteGroup
            ) { group in
                Button(L("删除", "Delete"), role: .destructive) {
                    state.deleteGroup(group)
                    actions.onBotDeleted(group.id)
                    pendingDeleteGroup = nil
                }
            } message: { _ in
                Text(L("群聊记录会一并删除，成员 Bot 不受影响。", "The group's messages are deleted too; member Bots are not affected."))
            }
            .task { await state.refreshBotStates() }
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
        Button { isBotInfoPresented.toggle() } label: {
            Group {
                switch target {
                case .bot(let bot):
                    BotSessionHeader(
                        bot: bot,
                        status: state.status(of: bot),
                        agentName: state.agent(for: bot)?.name,
                        enabledScheduleCount: state.enabledScheduleCount(for: bot),
                        scheduleAlertLevel: state.scheduleAlertLevel(for: bot),
                        scheduleAlertSummary: state.scheduleAlertSummary(for: bot)
                    )
                case .group(let group):
                    GroupSessionHeader(
                        group: group,
                        members: state.members(of: target),
                        busyCount: state.busyMembers(of: group).count
                    )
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
            switch target {
            case .bot(let bot):
                BotInfoPopover(
                    botId: bot.id,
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
            case .group(let group): GroupInfoPopover(groupId: group.id, state: state)
            }
        }
        .contextMenu {
            if let onOpenWindow = actions.onOpenWindow {
                Button(L("在新窗口中打开", "Open in New Window"), systemImage: "macwindow.badge.plus") { onOpenWindow(target) }
            }
            if let onFocusInMainWindow = actions.onFocusInMainWindow {
                Button(L("在主窗口中打开", "Open in Main Window"), systemImage: "macwindow") { onFocusInMainWindow(target) }
            }
            if let bot = target.bot {
                switch state.sessionTerminalEntry {
                case .rex:
                    Button(L("在 Rex 中打开会话", "Open Session in Rex"), systemImage: SessionTerminalEntry.symbolName) { state.openInRex(for: bot) }
                case .terminal:
                    Button(L("在终端中打开会话", "Open Session in Terminal"), systemImage: SessionTerminalEntry.symbolName) { state.openAttachInTerminal(for: bot) }
                }
            }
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

                Button { isMoreMenuPresented.toggle() } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: Self.pillButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isHoveringMoreArea = $0 }
                .accessibilityLabel(L("更多", "More"))
                .help(L("更多 (⌘K)", "More (⌘K)"))
            }
            .padding(.horizontal, DS.Spacing.xs)
            .frame(height: WindowLayout.controlHeight)
            .glassEffect(.regular.interactive(), in: .capsule)
        } else {
            Button { isMoreMenuPresented.toggle() } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .onHover { isHoveringMoreArea = $0 }
            .accessibilityLabel(L("更多", "More"))
            .help(L("更多 (⌘K)", "More (⌘K)"))
        }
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
