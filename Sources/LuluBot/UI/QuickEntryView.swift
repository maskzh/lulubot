import AppKit
import LuluBotCore
import SwiftUI
import UniformTypeIdentifiers

/// 聊天主窗口：左侧常驻 Bot 头像栏（双击打开独立窗口）+ 统一对话区组件
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotWindow: (Bot) -> Void
    let onBotDeleted: (String) -> Void
    let onOpenSettings: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    /// 实测 macOS 27 unified 红绿灯左缘 20pt、三灯总宽 59pt（20..79pt），20 + 59 + 20 = 99pt 严格左右对称
    static var railWidth: CGFloat { WindowLayout.railWidth }
    nonisolated static let rootCoordinateSpace = "quick-entry-root"

    @State private var pendingRailDeleteBot: Bot?
    @State private var isNewBotMenuPresented = false
    @State private var newBotButtonFrame: CGRect = .zero
    @State private var newBotMenuSize: CGSize = .zero
    @State private var newBotSelectedIndex = 0
    @State private var isHoveringNewBotArea = false
    @State private var newBotMonitor = PopoverEventMonitor()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var installedAgents: [ExternalAgent] {
        state.agents.filter(\.isInstalled)
    }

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
                onOpenBotWindow: onOpenBotWindow,
                onRequestDelete: { pendingRailDeleteBot = $0 },
                onShowShortcuts: { state.shortcutsToggleRevision += 1 },
                onOpenSettings: onOpenSettings
            )
            .frame(width: Self.railWidth)
            // 与 macOS 27 系统应用一致：侧栏铺满整高、用系统侧栏材质（浅色 / 深色自动适配），靠底色与内容区区分，不画分隔线
            .background { SidebarMaterial().ignoresSafeArea() }

            BotChatPanelContent(
                state: state,
                bot: state.selectedBot,
                isStandalone: false,
                isPinned: false,
                onTogglePin: nil,
                moreMenuToggleTrigger: state.moreMenuToggleRevision,
                addMenuToggleTrigger: state.addMenuToggleRevision,
                shortcutsToggleTrigger: state.shortcutsToggleRevision,
                botInfoToggleTrigger: state.botInfoToggleRevision,
                onDismiss: onDismiss,
                onOpenBotWindow: onOpenBotWindow,
                onFocusInMainWindow: nil,
                onBotDeleted: onBotDeleted,
                onShowPermissions: onShowPermissions,
                onRegionScreenshot: onRegionScreenshot
            )
        }
        .coordinateSpace(name: Self.rootCoordinateSpace)
        .overlay {
            GeometryReader { container in
                if isNewBotMenuPresented {
                    let menuX = WindowLayout.railWidth + WindowLayout.popoverSpacing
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
                        }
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

    private var clampedNewBotIndex: Int {
        guard !installedAgents.isEmpty else { return 0 }
        return min(max(newBotSelectedIndex, 0), installedAgents.count - 1)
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
        let count = agents.count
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

/// 单个 Bot 的独立聊天窗口（无左侧栏，与主窗口复用同一套 BotChatPanelContent 工具栏与更多菜单）
struct BotStandaloneView: View {
    let botId: String
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onFocusInMainWindow: (Bot) -> Void
    let onBotDeleted: (String) -> Void
    let onTogglePin: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
        let _ = state.featureSettings.language
        BotChatPanelContent(
            state: state,
            bot: bot,
            isStandalone: true,
            isPinned: state.pinnedBotIds.contains(botId),
            onTogglePin: onTogglePin,
            moreMenuToggleTrigger: state.moreMenuToggleByBot[botId] ?? 0,
            addMenuToggleTrigger: state.addMenuToggleByBot[botId] ?? 0,
            shortcutsToggleTrigger: state.shortcutsToggleByBot[botId] ?? 0,
            botInfoToggleTrigger: 0,
            onDismiss: onDismiss,
            onOpenBotWindow: nil,
            onFocusInMainWindow: onFocusInMainWindow,
            onBotDeleted: onBotDeleted,
            onShowPermissions: onShowPermissions,
            onRegionScreenshot: onRegionScreenshot
        )
        .background(WindowMaterialBackground(material: state.windowMaterial(for: botId)))
    }
}

// MARK: - 主窗口与独立窗口共享的统一对话面板（工具栏、Bot 信息弹出框、右对齐更多菜单 ⌘K、拖拽与删除确认）

private struct BotChatPanelContent: View {
    @Bindable var state: AppState
    let bot: Bot?
    let isStandalone: Bool
    let isPinned: Bool
    let onTogglePin: (() -> Void)?
    let moreMenuToggleTrigger: Int
    let addMenuToggleTrigger: Int
    let shortcutsToggleTrigger: Int
    let botInfoToggleTrigger: Int
    let onDismiss: () -> Void
    let onOpenBotWindow: ((Bot) -> Void)?
    let onFocusInMainWindow: ((Bot) -> Void)?
    let onBotDeleted: (String) -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    @State private var isDropTargeted = false
    @State private var isBotInfoPresented = false
    @State private var isMoreMenuPresented = false
    @State private var isShortcutsPresented = false
    @State private var isHoveringMoreArea = false
    @State private var pendingDeleteBot: Bot?
    /// 主窗口最近访问的 Bot LRU 列表（最多保活 6 个：切换 Bot 零重建、自然保留各自滚动位置；且每个 Bot 仅观察自己的 BotConversationModel，隐藏项零陪跑重算）
    private static let maxMountedBots = 6
    /// 隐藏保活 Bot 的水平移出距离：SwiftUI List 底层 NSScrollView 会忽略 allowsHitTesting(false) 与 zIndex，移出视口外可彻底避免拦截滚轮事件
    private static let offscreenHideOffset: CGFloat = 100_000
    @State private var mountedBotOrder: [String] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                if isMoreMenuPresented, let targetBot = bot {
                    QuickCommandMenuPopover(
                        state: state,
                        targetBot: targetBot,
                        isStandalone: isStandalone,
                        isHoveringAnchorArea: { isHoveringMoreArea },
                        onClose: { isMoreMenuPresented = false },
                        onOpenBotWindow: { target in
                            isMoreMenuPresented = false
                            onOpenBotWindow?(target)
                        },
                        onFocusInMainWindow: { target in
                            isMoreMenuPresented = false
                            onFocusInMainWindow?(target)
                        },
                        onRequestDelete: { target in
                            isMoreMenuPresented = false
                            pendingDeleteBot = target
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
                handleFileDrop(providers: providers, state: state, botId: bot?.id)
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
            .task { await state.refreshBotStates() }
    }

    @ViewBuilder
    private var conversationBody: some View {
        if let bot {
            Group {
                if isStandalone {
                    ChatTranscriptView(state: state, bot: bot)
                } else {
                    ZStack {
                        ForEach(state.bots.filter { mountedBotOrder.contains($0.id) || $0.id == bot.id }) { mountedBot in
                            let isActive = mountedBot.id == bot.id
                            ChatTranscriptView(state: state, bot: mountedBot)
                                .opacity(isActive ? 1 : 0)
                                .offset(x: isActive ? 0 : Self.offscreenHideOffset)
                                .allowsHitTesting(isActive)
                                .accessibilityHidden(!isActive)
                                .zIndex(isActive ? 1 : 0)
                        }
                    }
                    .onAppear { touchMountedBot(bot.id) }
                    .onChange(of: bot.id) { _, newId in touchMountedBot(newId) }
                    .onChange(of: state.bots.map(\.id)) { _, liveIds in
                        let liveSet = Set(liveIds)
                        mountedBotOrder.removeAll { !liveSet.contains($0) }
                    }
                }
            }
            // 上下边缘都只用系统滚动边缘效果（顶部工具栏、底部 safeAreaBar 输入框），任何窗口材质下都一致
            .environment(\.chatFontSize, state.featureSettings.chatFontSize)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaBar(edge: .bottom, spacing: 0) {
                // 授权 / 提问时以浮动面板覆盖输入框，处理完成前不能继续输入（草稿保存在 AppState，收起后原样恢复）
                Group {
                    if BotInteractionDock.isNeeded(state: state, bot: bot) {
                        BotInteractionDock(state: state, bot: bot)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        ChatComposerView(
                            state: state,
                            bot: bot,
                            addMenuToggleTrigger: addMenuToggleTrigger,
                            onRegionScreenshot: onRegionScreenshot
                        )
                        .transition(.opacity)
                    }
                }
                .animation(DS.Motion.standard, value: BotInteractionDock.isNeeded(state: state, bot: bot))
            }
            .navigationTitle(bot.name)
        } else {
            ContentUnavailableView(
                isStandalone ? L("Bot 已不存在", "Bot No Longer Exists") : L("没有 Bot", "No Bots"),
                systemImage: isStandalone ? "person.slash" : "person.2"
            )
            .navigationTitle(L10n.appName)
        }
    }

    /// 顶部浮动 Liquid Glass 操作栏：共用 GlassEffectContainer 合并玻璃采样，与底部输入框严格等距等高
    private var floatingTopBar: some View {
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                if let bot {
                    Button { isBotInfoPresented.toggle() } label: {
                        BotSessionHeader(
                            bot: bot,
                            status: state.status(of: bot),
                            agentName: state.agent(for: bot)?.name,
                            activeSubagentCount: state.subagents(for: bot).count
                        )
                        .padding(.leading, DS.Spacing.sm)
                        .padding(.trailing, DS.Spacing.lg)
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
                        BotInfoPopover(botId: bot.id, state: state)
                    }
                    .contextMenu {
                        if let onOpenBotWindow {
                            Button(L("在新窗口中打开", "Open in New Window"), systemImage: "macwindow.badge.plus") { onOpenBotWindow(bot) }
                        }
                        if let onFocusInMainWindow {
                            Button(L("在主窗口中打开", "Open in Main Window"), systemImage: "macwindow") { onFocusInMainWindow(bot) }
                        }
                        Button(L("在终端中打开会话", "Open Session in Terminal"), systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                        if state.isRexInstalled {
                            Button(L("在 Rex 中打开会话", "Open Session in Rex"), systemImage: "apple.terminal.on.rectangle") { state.openInRex(for: bot) }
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

    private func touchMountedBot(_ botId: String) {
        mountedBotOrder.removeAll { $0 == botId }
        mountedBotOrder.append(botId)
        if mountedBotOrder.count > Self.maxMountedBots {
            mountedBotOrder.removeFirst(mountedBotOrder.count - Self.maxMountedBots)
        }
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
