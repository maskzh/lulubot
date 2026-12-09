import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UniformTypeIdentifiers

/// 聊天主窗口：左侧常驻 Bot 与群聊头像栏（双击打开独立窗口）+ 统一对话区组件
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenWindow: (ChatTarget) -> Void
    let onBotDeleted: (String) -> Void
    let onOpenSettings: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    /// 实测 macOS 27 unified 红绿灯左缘 20pt、三灯总宽 59pt（20..79pt），20 + 59 + 20 = 99pt 严格左右对称
    static var railWidth: CGFloat { WindowLayout.railWidth }
    nonisolated static let rootCoordinateSpace = "quick-entry-root"

    @State private var pendingRailDeleteBot: Bot?
    @State private var pendingDeleteGroup: BotGroup?
    @State private var isNewGroupSheetPresented = false
    @State private var isNewBotMenuPresented = false
    @State private var newBotButtonFrame: CGRect = .zero
    @State private var newBotMenuSize: CGSize = .zero
    @State private var newBotSelectedIndex = 0
    @State private var isHoveringNewBotArea = false
    @State private var newBotMonitor = PopoverEventMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var installedAgents: [ExternalAgent] {
        state.agents.filter(state.isAgentInstalled)
    }

    /// 已开启协作、可加入群聊的 Bot
    private var collaborativeBots: [Bot] {
        state.bots.filter { $0.isToolGroupEnabled(.collaboration) }
    }

    /// 至少有 2 个开启协作的 Bot 才能建群
    private var canCreateGroup: Bool { collaborativeBots.count >= BotGroup.minMembers }

    /// 新建菜单的行数：各 Agent + 可选的「新建群聊」
    private var newBotMenuRowCount: Int { installedAgents.count + (canCreateGroup ? 1 : 0) }

    var body: some View {
        let _ = state.featureSettings.language
        if state.needsOnboarding {
            OnboardingView(state: state)
        } else {
            mainContent
        }
    }

    private var mainContent: some View {
        HStack(spacing: 0) {
            BotRail(
                state: state,
                isNewBotMenuPresented: isNewBotMenuPresented,
                onToggleNewBotMenu: toggleNewBotMenu,
                onNewBotButtonHover: { isHoveringNewBotArea = $0 },
                onNewBotButtonFrameChange: { newBotButtonFrame = $0 },
                onOpenWindow: onOpenWindow,
                onRequestDelete: { pendingRailDeleteBot = $0 },
                onRequestDeleteGroup: { pendingDeleteGroup = $0 },
                onShowShortcuts: { state.shortcutsToggleRevision += 1 },
                onOpenSettings: onOpenSettings
            )
            .frame(width: Self.railWidth)
            // 与 macOS 27 系统应用一致：侧栏铺满整高、用系统侧栏材质（浅色 / 深色自动适配），靠底色与内容区区分，不画分隔线
            .background { SidebarMaterial().ignoresSafeArea() }

            detailPane
                // 显式声明占满剩余空间，避免 HStack 在窗口缩放每帧反复探测 detailPane 的灵活性尺寸（可消除 ~2.3× 重复布局）
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .coordinateSpace(name: Self.rootCoordinateSpace)
        .overlay {
            GeometryReader { container in
                if isNewBotMenuPresented {
                    // 紧贴「+」按钮右缘弹出，与其他浮动菜单同样的间距
                    let menuX = newBotButtonFrame.maxX + WindowLayout.popoverSpacing
                    let rawY = newBotButtonFrame.minY
                    let maxY = max(WindowLayout.edgeVerticalInset, container.size.height - WindowLayout.edgeVerticalInset - newBotMenuSize.height)
                    let menuY = min(max(rawY, WindowLayout.edgeVerticalInset), maxY)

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
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { newBotMenuSize = $0 }
                    .onHover { isHoveringNewBotArea = $0 }
                    .position(
                        x: menuX + newBotMenuSize.width / 2,
                        y: menuY + newBotMenuSize.height / 2
                    )
                    .opacity(newBotMenuSize.width > 0 ? 1 : 0)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94, anchor: .topLeading).combined(with: .opacity))
                }
            }
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: isNewBotMenuPresented)
        }
        .background(.windowBackground)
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
        .confirmationDialog(
            L("删除「\(pendingRailDeleteBot?.name ?? "")」？", "Delete \"\(pendingRailDeleteBot?.name ?? "")\"?"),
            isPresented: Binding(
                get: { pendingRailDeleteBot != nil },
                set: { if !$0 { pendingRailDeleteBot = nil } }
            ),
            presenting: pendingRailDeleteBot
        ) { target in
            Button(L("删除", "Delete"), role: .destructive) {
                let id = target.id
                state.deleteBot(target)
                onBotDeleted(id)
                pendingRailDeleteBot = nil
            }
        } message: { _ in
            Text(L("仅移除 Bot 记录，本地工作目录会保留。", "Only removes the Bot entry; its local workspace directory is preserved."))
        }
    }

    /// 右侧对话区：Bot 与群聊共用同一套对话面板
    private var detailPane: some View {
        BotChatPanelContent(
            state: state,
            target: state.selectedTarget,
            isStandalone: false,
            isPinned: false,
            onTogglePin: nil,
            moreMenuToggleTrigger: state.moreMenuToggleRevision,
            addMenuToggleTrigger: state.addMenuToggleRevision,
            shortcutsToggleTrigger: state.shortcutsToggleRevision,
            botInfoToggleTrigger: state.botInfoToggleRevision,
            onDismiss: onDismiss,
            onOpenWindow: onOpenWindow,
            onFocusInMainWindow: nil,
            onBotDeleted: onBotDeleted,
            onShowPermissions: onShowPermissions,
            onRegionScreenshot: onRegionScreenshot
        )
        .sheet(isPresented: $isNewGroupSheetPresented) {
            NewGroupSheet(
                bots: collaborativeBots,
                onCreate: { draft in
                    isNewGroupSheetPresented = false
                    state.createGroup(draft)
                },
                onCancel: { isNewGroupSheetPresented = false }
            )
        }
        .confirmationDialog(
            L("删除群聊「\(pendingDeleteGroup?.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.name ?? "")\"?"),
            isPresented: Binding(
                get: { pendingDeleteGroup != nil },
                set: { if !$0 { pendingDeleteGroup = nil } }
            ),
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

// MARK: - Bot 独立窗口

/// 单个 Bot 或群聊的独立聊天窗口（无左侧栏，与主窗口复用同一套 BotChatPanelContent 工具栏与更多菜单）
struct BotStandaloneView: View {
    /// 会话 id（Bot id 或群 id）
    let botId: String
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onFocusInMainWindow: (ChatTarget) -> Void
    let onBotDeleted: (String) -> Void
    let onTogglePin: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    private var target: ChatTarget? {
        state.target(for: botId)
    }

    var body: some View {
        let _ = state.featureSettings.language
        BotChatPanelContent(
            state: state,
            target: target,
            isStandalone: true,
            isPinned: state.pinnedBotIds.contains(botId),
            onTogglePin: onTogglePin,
            moreMenuToggleTrigger: state.moreMenuToggleByBot[botId] ?? 0,
            addMenuToggleTrigger: state.addMenuToggleByBot[botId] ?? 0,
            shortcutsToggleTrigger: state.shortcutsToggleByBot[botId] ?? 0,
            botInfoToggleTrigger: 0,
            onDismiss: onDismiss,
            onOpenWindow: nil,
            onFocusInMainWindow: onFocusInMainWindow,
            onBotDeleted: onBotDeleted,
            onShowPermissions: onShowPermissions,
            onRegionScreenshot: onRegionScreenshot
        )
        .background(.windowBackground)
    }
}

// MARK: - 主窗口与独立窗口共享的统一对话面板（工具栏、Bot 信息弹出框、右对齐更多菜单 ⌘K、拖拽与删除确认）

private struct BotChatPanelContent: View {
    @Bindable var state: AppState
    let target: ChatTarget?
    let isStandalone: Bool
    let isPinned: Bool
    let onTogglePin: (() -> Void)?
    let moreMenuToggleTrigger: Int
    let addMenuToggleTrigger: Int
    let shortcutsToggleTrigger: Int
    let botInfoToggleTrigger: Int
    let onDismiss: () -> Void
    let onOpenWindow: ((ChatTarget) -> Void)?
    let onFocusInMainWindow: ((ChatTarget) -> Void)?
    let onBotDeleted: (String) -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    @State private var isDropTargeted = false
    @State private var isBotInfoPresented = false
    @State private var isMoreMenuPresented = false
    @State private var isShortcutsPresented = false
    @State private var isHoveringMoreArea = false
    @State private var pendingMakeLeadBot: Bot?
    @State private var pendingDeleteBot: Bot?
    @State private var pendingDeleteGroup: BotGroup?
    /// 主窗口会话 LRU 保活控制器（LRU 顺序与驱动视图挂载的稳定集合解耦，切换已挂载会话零二次重绘）
    @State private var mountController = ConversationMountController()
    /// 各会话前台可见性闸门表（稳定引用，切换会话仅翻转对应 gate）
    @State private var gateStore = ActivityGateStore()
    /// 保活栈中各隐藏会话的冻结尺寸缓存（稳定引用，避免窗口缩放时后台会话同步重排）
    @State private var deckSizeCache = ConversationDeckSizeCache()
    /// 稳定只创建一次的链接打开处理器，注入在对话区外层，避免每次切换会话重建闭包击穿子视图 `.equatable()` 隔离
    @State private var openURLAction: OpenURLAction
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        state: AppState,
        target: ChatTarget?,
        isStandalone: Bool,
        isPinned: Bool,
        onTogglePin: (() -> Void)?,
        moreMenuToggleTrigger: Int,
        addMenuToggleTrigger: Int,
        shortcutsToggleTrigger: Int,
        botInfoToggleTrigger: Int,
        onDismiss: @escaping () -> Void,
        onOpenWindow: ((ChatTarget) -> Void)?,
        onFocusInMainWindow: ((ChatTarget) -> Void)?,
        onBotDeleted: @escaping (String) -> Void,
        onShowPermissions: @escaping () -> Void,
        onRegionScreenshot: @escaping () -> Void
    ) {
        self.state = state
        self.target = target
        self.isStandalone = isStandalone
        self.isPinned = isPinned
        self.onTogglePin = onTogglePin
        self.moreMenuToggleTrigger = moreMenuToggleTrigger
        self.addMenuToggleTrigger = addMenuToggleTrigger
        self.shortcutsToggleTrigger = shortcutsToggleTrigger
        self.botInfoToggleTrigger = botInfoToggleTrigger
        self.onDismiss = onDismiss
        self.onOpenWindow = onOpenWindow
        self.onFocusInMainWindow = onFocusInMainWindow
        self.onBotDeleted = onBotDeleted
        self.onShowPermissions = onShowPermissions
        self.onRegionScreenshot = onRegionScreenshot
        let initialMount = ConversationMountController()
        let initialGates = ActivityGateStore()
        if let id = target?.id {
            initialMount.touch(id)
            initialGates.setActive(id)
        }
        _mountController = State(initialValue: initialMount)
        _gateStore = State(initialValue: initialGates)
        _openURLAction = State(initialValue: ChatTranscriptView.makeOpenURLAction(state: state))
    }

    var body: some View {
        conversationBody
            .toolbar(removing: .title)
            // 顶栏用 safeAreaBar 挂载才能获得系统滚动边缘效果；顶栏自己占位标题栏区域，内容不再另留标题栏安全区
            .safeAreaBar(edge: .top, spacing: 0) {
                floatingTopBar
            }
            .ignoresSafeArea(.container, edges: .top)
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                        .strokeBorder(BrandTheme.accent, lineWidth: DS.Stroke.dropRing)
                        .padding(DS.Spacing.xxs)
                        .allowsHitTesting(false)
                }
            }
            // 主窗口与独立窗口完全一致：向下右对齐的原生 Liquid Glass 更多菜单（⌘K）
            .overlay(alignment: .topTrailing) {
                if isMoreMenuPresented, let target {
                    QuickCommandMenuPopover(
                        state: state,
                        target: target,
                        isStandalone: isStandalone,
                        isHoveringAnchorArea: { isHoveringMoreArea },
                        onClose: { isMoreMenuPresented = false },
                        onOpenWindow: { target in
                            isMoreMenuPresented = false
                            onOpenWindow?(target)
                        },
                        onFocusInMainWindow: { target in
                            isMoreMenuPresented = false
                            onFocusInMainWindow?(target)
                        },
                        onRequestDeleteGroup: { group in
                            isMoreMenuPresented = false
                            pendingDeleteGroup = group
                        }
                    )
                    .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
                    .padding(.top, WindowLayout.topMenuOffset)
                    .padding(.trailing, WindowLayout.edgeHorizontalInset)
                    .ignoresSafeArea(.container, edges: .top)
                    .onHover { isHoveringMoreArea = $0 }
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                }
            }
            .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: isMoreMenuPresented)
            .onDrop(of: [.fileURL, .url, .image], isTargeted: $isDropTargeted) { providers in
                handleFileDrop(providers: providers, state: state, botId: target?.id)
            }
            .onChange(of: moreMenuToggleTrigger) { _, _ in
                isMoreMenuPresented.toggle()
            }
            .onChange(of: shortcutsToggleTrigger) { _, _ in
                isMoreMenuPresented = false
                isShortcutsPresented.toggle()
            }
            .onChange(of: botInfoToggleTrigger) { _, _ in
                isBotInfoPresented.toggle()
            }
            .sheet(isPresented: $isShortcutsPresented) {
                ShortcutsReferenceSheet(
                    quickEntryDisplay: state.quickEntryHotKey?.display ?? L("未设置", "Not Set"),
                    rexInstalled: state.isRexInstalled,
                    onClose: { isShortcutsPresented = false }
                )
            }
            .alert(
                L("将「\(pendingMakeLeadBot?.name ?? "")」设为 Lead？", "Set \"\(pendingMakeLeadBot?.name ?? "")\" as Lead?"),
                isPresented: Binding(
                    get: { pendingMakeLeadBot != nil },
                    set: { if !$0 { pendingMakeLeadBot = nil } }
                ),
                presenting: pendingMakeLeadBot
            ) { target in
                Button(L("设为 Lead", "Set as Lead")) {
                    state.makeLead(target)
                    pendingMakeLeadBot = nil
                }
                Button(L("取消", "Cancel"), role: .cancel) {
                    pendingMakeLeadBot = nil
                }
            } message: { target in
                Text(L("当前 Lead 会转为普通成员，由「\(target.name)」接任 Lead。", "The current Lead will become a regular member, and \"\(target.name)\" will become the new Lead."))
            }
            .confirmationDialog(
                L("删除「\(pendingDeleteBot?.name ?? "")」？", "Delete \"\(pendingDeleteBot?.name ?? "")\"?"),
                isPresented: Binding(
                    get: { pendingDeleteBot != nil },
                    set: { if !$0 { pendingDeleteBot = nil } }
                ),
                presenting: pendingDeleteBot
            ) { target in
                Button(L("删除", "Delete"), role: .destructive) {
                    let id = target.id
                    state.deleteBot(target)
                    onBotDeleted(id)
                    pendingDeleteBot = nil
                }
            } message: { _ in
                Text(L("只会移除 \(L10n.appName) 中的记录，工作目录仍保留在磁盘上。", "Only removes the Bot from \(L10n.appName); its workspace stays on disk."))
            }
            .confirmationDialog(
                L("删除群聊「\(pendingDeleteGroup?.name ?? "")」？", "Delete group \"\(pendingDeleteGroup?.name ?? "")\"?"),
                isPresented: Binding(
                    get: { pendingDeleteGroup != nil },
                    set: { if !$0 { pendingDeleteGroup = nil } }
                ),
                presenting: pendingDeleteGroup
            ) { group in
                Button(L("删除", "Delete"), role: .destructive) {
                    state.deleteGroup(group)
                    onBotDeleted(group.id)
                    pendingDeleteGroup = nil
                }
            } message: { _ in
                Text(L("群聊记录会一并删除，成员 Bot 不受影响。", "The group's messages are deleted too; member Bots are not affected."))
            }
            .task { await state.refreshBotStates() }
    }

    /// 所有可保活的会话（Bot 在前，群聊在后）
    private var allTargets: [ChatTarget] {
        state.bots.map(ChatTarget.bot) + state.groups.map(ChatTarget.group)
    }

    /// 需要用户处理授权 / 提问的 Bot（群聊取第一个有待处理事项的成员）
    private func interactionBot(for target: ChatTarget) -> Bot? {
        state.members(of: target).first { BotInteractionDock.isNeeded(state: state, bot: $0) }
    }

    @ViewBuilder
    private var conversationBody: some View {
        if let target {
            Group {
                if isStandalone {
                    ChatTranscriptView(state: state, target: target)
                        .equatable()
                } else {
                    MainConversationDeck(
                        state: state,
                        activeTargetId: target.id,
                        allTargets: allTargets,
                        railTargetIds: state.railTargets.map(\.id),
                        mountController: mountController,
                        gateStore: gateStore,
                        deckSizeCache: deckSizeCache
                    )
                    .equatable()
                    .background {
                        ActiveConversationCoordinator(
                            activeTargetId: target.id,
                            liveTargetIds: allTargets.map(\.id),
                            mountController: mountController,
                            gateStore: gateStore,
                            deckSizeCache: deckSizeCache
                        )
                    }
                }
            }
            // 链接与文件操作环境统一在对话区外层稳定一次注入，避免切换会话时穿透击穿 List 子树隔离
            .environment(\.openURL, openURLAction)
            .environment(\.fileLocationActions, ChatTranscriptView.fileLocationActions)
            // 上下边缘都只用系统滚动边缘效果（顶部工具栏、底部 safeAreaBar 输入框），任何窗口材质下都一致
            .environment(\.chatFontSize, state.featureSettings.chatFontSize)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                // 授权 / 提问时以浮动面板覆盖输入框，处理完成前不能继续输入（草稿保存在 AppState，收起后原样恢复）
                let pendingBot = interactionBot(for: target)
                let blockingSurfaces = state.members(of: target).flatMap(state.pendingBlockingSurfaces(for:))
                Group {
                    if let pendingBot {
                        BotInteractionDock(state: state, bot: pendingBot)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        // 等待作答的卡片以玻璃浮层盖在输入框上；输入框始终保留（草稿、焦点不受影响），被盖住时不可点
                        ZStack(alignment: .bottom) {
                            ChatComposerView(
                                state: state,
                                target: target,
                                addMenuToggleTrigger: addMenuToggleTrigger,
                                onRegionScreenshot: onRegionScreenshot
                            )
                            .opacity(blockingSurfaces.isEmpty ? 1 : 0)
                            .allowsHitTesting(blockingSurfaces.isEmpty)
                            if !blockingSurfaces.isEmpty {
                                BotInteractionDock.frame(
                                    BlockingSurfaceDock(surfaces: blockingSurfaces) { state.dismissSurface($0) } onAction: { surface, name, context, data in
                                        state.submitSurfaceAction(surface, actionName: name, context: context, data: data)
                                    }
                                )
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                            }
                        }
                    }
                }
                .animation(DS.Motion.standard, value: pendingBot?.id)
                .animation(DS.Motion.standard, value: blockingSurfaces.map(\.id))
            }
            .navigationTitle(target.name)
        } else {
            ContentUnavailableView(
                isStandalone ? L("对话已不存在", "Conversation No Longer Exists") : L("没有 Bot", "No Bots"),
                systemImage: isStandalone ? "person.slash" : "person.2"
            )
            .navigationTitle(L10n.appName)
        }
    }

    /// 顶部浮动 Liquid Glass 操作栏：共用 GlassEffectContainer 合并玻璃采样，与底部输入框严格等距等高
    private var floatingTopBar: some View {
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                if let target {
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
                    .popover(
                        isPresented: $isBotInfoPresented,
                        attachmentAnchor: .rect(.bounds),
                        arrowEdge: .bottom
                    ) {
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
                        if let onOpenWindow {
                            Button(L("在新窗口中打开", "Open in New Window"), systemImage: "macwindow.badge.plus") { onOpenWindow(target) }
                        }
                        if let onFocusInMainWindow {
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

                HStack(spacing: DS.Spacing.md) {
                    Spacer(minLength: 0)

                    if !state.missingPermissions.isEmpty {
                        Button(action: onShowPermissions) {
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

                    if isStandalone, let onTogglePin {
                        HStack(spacing: DS.Spacing.xxs) {
                            Button(action: onTogglePin) {
                                Image(systemName: isPinned ? "pin.fill" : "pin")
                                    .font(.callout.weight(.medium))
                                    .rotationEffect(.degrees(45))
                                    .foregroundStyle(isPinned ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                                    .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: isPinned)
                                    .frame(width: 34, height: WindowLayout.controlHeight)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isPinned ? L("取消置顶", "Unpin Window") : L("置于最前", "Pin on Top"))
                            .help(isPinned ? L("取消置顶 (⌥⌘P)", "Unpin Window (⌥⌘P)") : L("置于最前 (⌥⌘P)", "Pin on Top (⌥⌘P)"))

                            Button {
                                isMoreMenuPresented.toggle()
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .frame(width: 34, height: WindowLayout.controlHeight)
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
                        Button {
                            isMoreMenuPresented.toggle()
                        } label: {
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
        }
        .padding(.top, WindowLayout.edgeVerticalInset)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
    }
}

private func handleFileDrop(providers: [NSItemProvider], state: AppState, botId: String?) -> Bool {
    var handled = false
    for provider in providers {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? item as? URL
                guard let url else { return }
                Task { @MainActor in state.addDroppedURLs([url], for: botId) }
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            handled = true
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                guard let data,
                      let img = NSImage(data: data),
                      let tiff = img.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return }
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("dropped-\(UUID().uuidString.prefix(6)).png")
                guard (try? png.write(to: tempURL, options: .atomic)) != nil else { return }
                Task { @MainActor in state.addDroppedURLs([tempURL], for: botId) }
            }
        } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            handled = true
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? item as? URL
                guard let url else { return }
                Task { @MainActor in state.addDroppedURLs([url], for: botId) }
            }
        }
    }
    return handled
}

/// 主窗口会话栈：由 `ConversationDeckLayout` 隔离隐藏会话的布局尺寸（窗口缩放时仅活跃会话响应，切入时一次性同步），
/// 各 `ChatTranscriptView` 靠 `.equatable()` 隔离，切会话时零子视图重算与零 `NSScrollView` 拔插。
private struct MainConversationDeck: View, Equatable {
    let state: AppState
    let activeTargetId: String
    let allTargets: [ChatTarget]
    let railTargetIds: [String]
    let mountController: ConversationMountController
    let gateStore: ActivityGateStore
    let deckSizeCache: ConversationDeckSizeCache

    nonisolated static func == (lhs: MainConversationDeck, rhs: MainConversationDeck) -> Bool {
        lhs.state === rhs.state
            && lhs.activeTargetId == rhs.activeTargetId
            && lhs.allTargets == rhs.allTargets
            && lhs.railTargetIds == rhs.railTargetIds
            && lhs.mountController === rhs.mountController
            && lhs.gateStore === rhs.gateStore
            && lhs.deckSizeCache === rhs.deckSizeCache
    }

    var body: some View {
        let mountedSet = mountController.mountedIds
        ConversationDeckLayout(activeId: activeTargetId, sizeCache: deckSizeCache) {
            ForEach(allTargets.filter { mountedSet.contains($0.id) }) { mounted in
                // 不在 ChatTranscriptView 上动态切换 `.opacity(0)` / `.zIndex` / `.offset` / `.allowsHitTesting`：
                // 这些修饰符变化会导致 SwiftUI DisplayList.ViewUpdater 重新挂接容器并拔插整棵 NSScrollView/NSTableView
                // （触发全表 _setWindow:、KVO 拆建、KeyViewLoop 重算与行高重新测量，单次高达 300–600ms）。
                // 改为由 activityGate 直接翻转底层 NSScrollView.isHidden（AppKit 原生阻断命中测试、滚轮与绘制，且零拔插），
                // 并由 ConversationDeckLayout 冻结隐藏会话的布局提案尺寸，避免主窗口缩放时后台会话跟着重排。
                ChatTranscriptView(
                    state: state,
                    target: mounted,
                    activityGate: gateStore.gate(for: mounted.id)
                )
                .equatable()
                .conversationDeckItem(id: mounted.id)
            }
        }
        .task(id: railTargetIds) {
            // 首屏渲染稳定后按侧栏顺序空闲预挂载其余活跃会话，首次点击即零延迟切换（与 iOS 共用节拍）
            try? await Task.sleep(for: ConversationMountPool.prewarmInitialDelay)
            while !Task.isCancelled, let nextId = mountController.nextPrewarmCandidate(from: railTargetIds) {
                mountController.recordPrewarmed(nextId)
                try? await Task.sleep(for: ConversationMountPool.prewarmStepInterval)
            }
        }
    }
}

/// 零尺寸会话切换协调器：在 `activeTargetId` / `liveTargetIds` 变化时同步 LRU 池、`ActivityGateStore` 与冻结尺寸缓存。
private struct ActiveConversationCoordinator: View {
    let activeTargetId: String
    let liveTargetIds: [String]
    let mountController: ConversationMountController
    let gateStore: ActivityGateStore
    let deckSizeCache: ConversationDeckSizeCache

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                let evicted = mountController.touch(activeTargetId)
                gateStore.remove(evicted)
                deckSizeCache.remove(evicted)
                gateStore.setActive(activeTargetId)
            }
            .onChange(of: activeTargetId) { _, newId in
                let evicted = mountController.touch(newId)
                gateStore.remove(evicted)
                deckSizeCache.remove(evicted)
                gateStore.setActive(newId)
            }
            .onChange(of: liveTargetIds) { _, liveIds in
                let removed = mountController.prune(keeping: Set(liveIds))
                gateStore.remove(removed)
                deckSizeCache.remove(removed)
            }
    }
}

/// 持有各会话的 `ConversationActivityGate` 引用表（非 `@Observable`，增删与激活切换绝不触发外层视图重绘）
@MainActor
private final class ActivityGateStore {
    private var gates: [String: ConversationActivityGate] = [:]
    private var currentActiveId: String?

    func gate(for id: String) -> ConversationActivityGate {
        if let existing = gates[id] { return existing }
        let created = ConversationActivityGate(isActive: currentActiveId == id)
        gates[id] = created
        return created
    }

    func setActive(_ id: String) {
        if let previous = currentActiveId, previous != id, let prevGate = gates[previous], prevGate.isActive {
            prevGate.isActive = false
        }
        currentActiveId = id
        for (key, gate) in gates {
            let shouldBeActive = key == id
            if gate.isActive != shouldBeActive {
                gate.isActive = shouldBeActive
            }
        }
    }

    func remove(_ ids: [String]) {
        for id in ids {
            gates.removeValue(forKey: id)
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
