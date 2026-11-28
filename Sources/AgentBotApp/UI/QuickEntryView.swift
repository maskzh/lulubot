import AppKit
import AgentBotCore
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
    static let railWidth: CGFloat = 99

    @State private var pendingRailDeleteBot: Bot?

    var body: some View {
        HStack(spacing: 0) {
            BotRail(
                state: state,
                onOpenBotWindow: onOpenBotWindow,
                onRequestDelete: { pendingRailDeleteBot = $0 }
            )
            .frame(width: Self.railWidth)

            Divider()
                .ignoresSafeArea(.container, edges: .top)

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
                onOpenSettings: onOpenSettings,
                onShowPermissions: onShowPermissions,
                onRegionScreenshot: onRegionScreenshot
            )
        }
        .background(.windowBackground)
        .confirmationDialog(
            "删除「\(pendingRailDeleteBot?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingRailDeleteBot != nil },
                set: { if !$0 { pendingRailDeleteBot = nil } }
            ),
            presenting: pendingRailDeleteBot
        ) { target in
            Button("删除", role: .destructive) {
                let id = target.id
                state.deleteBot(target)
                onBotDeleted(id)
                pendingRailDeleteBot = nil
            }
        } message: { _ in
            Text("仅移除 Bot 记录，本地工作目录会保留。")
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
    let onOpenSettings: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    private var bot: Bot? {
        state.bots.first { $0.id == botId }
    }

    var body: some View {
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
            onOpenSettings: onOpenSettings,
            onShowPermissions: onShowPermissions,
            onRegionScreenshot: onRegionScreenshot
        )
        .background(.windowBackground)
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
    let onOpenSettings: () -> Void
    let onShowPermissions: () -> Void
    let onRegionScreenshot: () -> Void

    @State private var isDropTargeted = false
    @State private var isBotInfoPresented = false
    @State private var isMoreMenuPresented = false
    @State private var isShortcutsPresented = false
    @State private var isHoveringMoreArea = false
    @State private var moreMenuDismissMonitor: Any?
    @State private var pendingDeleteBot: Bot?

    var body: some View {
        conversationBody
            .toolbar(removing: .title)
            .overlay(alignment: .top) {
                floatingTopBar
            }
            .overlay {
                if isDropTargeted {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(BrandTheme.accent, lineWidth: 3)
                        .padding(2)
                        .allowsHitTesting(false)
                }
            }
            // 主窗口与独立窗口完全一致：向下右对齐的原生 Liquid Glass 更多菜单（⌘K）
            .overlay(alignment: .topTrailing) {
                if isMoreMenuPresented {
                    QuickCommandMenuPopover(
                        state: state,
                        targetBot: bot,
                        isStandalone: isStandalone,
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
                        },
                        onShowShortcuts: {
                            isMoreMenuPresented = false
                            isShortcutsPresented = true
                        },
                        onOpenSettings: {
                            isMoreMenuPresented = false
                            onOpenSettings()
                        }
                    )
                    .glassEffect(.regular, in: .rect(cornerRadius: 16))
                    .padding(.top, ChatComposerView.verticalEdgeInset + ChatComposerView.fieldHeight + 8)
                    .padding(.trailing, ChatComposerView.horizontalEdgeInset)
                    .ignoresSafeArea(.container, edges: .top)
                    .onHover { isHoveringMoreArea = $0 }
                    .transition(.scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.18), value: isMoreMenuPresented)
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
                    quickEntryDisplay: state.quickEntryHotKey.display,
                    onClose: { isShortcutsPresented = false }
                )
            }
            .onChange(of: isMoreMenuPresented) { _, open in
                if open {
                    installMoreMenuDismissMonitor()
                } else {
                    removeMoreMenuDismissMonitor()
                }
            }
            .onDisappear { removeMoreMenuDismissMonitor() }
            .confirmationDialog(
                "删除「\(pendingDeleteBot?.name ?? "")」？",
                isPresented: Binding(
                    get: { pendingDeleteBot != nil },
                    set: { if !$0 { pendingDeleteBot = nil } }
                ),
                presenting: pendingDeleteBot
            ) { target in
                Button("删除", role: .destructive) {
                    let id = target.id
                    state.deleteBot(target)
                    onBotDeleted(id)
                    pendingDeleteBot = nil
                }
            } message: { _ in
                Text("只会移除 AgentBot 中的记录，工作目录仍保留在磁盘上。")
            }
            .task { await state.refreshBotStates() }
    }

    @ViewBuilder
    private var conversationBody: some View {
        if let bot {
            ChatTranscriptView(state: state, bot: bot)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .overlay(alignment: .top) {
                LinearGradient(
                    stops: [
                        .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.96), location: 0),
                        .init(color: Color(nsColor: .windowBackgroundColor).opacity(0.75), location: 0.55),
                        .init(color: Color(nsColor: .windowBackgroundColor).opacity(0), location: 1)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 68)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ChatComposerView(
                    state: state,
                    bot: bot,
                    addMenuToggleTrigger: addMenuToggleTrigger,
                    onRegionScreenshot: onRegionScreenshot
                )
            }
            .navigationTitle(bot.name)
        } else {
            ContentUnavailableView(
                isStandalone ? "Bot 已不存在" : "没有 Bot",
                systemImage: isStandalone ? "person.slash" : "person.2"
            )
            .navigationTitle("AgentBot")
        }
    }

    /// 顶部浮动 Liquid Glass 操作栏：与底部输入框保持完全一致的外边距（顶 14pt、右 16pt、高度 36pt）
    private var floatingTopBar: some View {
        ZStack {
            if let bot {
                Button { isBotInfoPresented.toggle() } label: {
                    BotSessionHeader(
                        bot: bot,
                        status: state.status(of: bot),
                        agentName: state.agent(for: bot)?.name
                    )
                    .padding(.leading, 6)
                    .padding(.trailing, 10)
                    .frame(height: ChatComposerView.fieldHeight)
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
                        Button("在新窗口中打开", systemImage: "macwindow.badge.plus") { onOpenBotWindow(bot) }
                    }
                    if let onFocusInMainWindow {
                        Button("在主窗口中打开", systemImage: "macwindow") { onFocusInMainWindow(bot) }
                    }
                    Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                    Button("在访达中显示目录", systemImage: "folder") { revealWorkspace(bot) }
                }
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)

                if !state.missingPermissions.isEmpty {
                    Button(action: onShowPermissions) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.orange)
                            .frame(width: ChatComposerView.fieldHeight, height: ChatComposerView.fieldHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .help("缺少系统权限")
                }

                if isStandalone, let onTogglePin {
                    HStack(spacing: 2) {
                        Button(action: onTogglePin) {
                            Image(systemName: isPinned ? "pin.fill" : "pin")
                                .font(.callout.weight(.medium))
                                .rotationEffect(.degrees(45))
                                .foregroundStyle(isPinned ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                                .animation(.snappy(duration: 0.2), value: isPinned)
                                .frame(width: 34, height: ChatComposerView.fieldHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(isPinned ? "取消置顶" : "置于最前")

                        Button {
                            isMoreMenuPresented.toggle()
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.body.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(width: 34, height: ChatComposerView.fieldHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { isHoveringMoreArea = $0 }
                        .help("更多 (⌘K)")
                    }
                    .padding(.horizontal, 4)
                    .frame(height: ChatComposerView.fieldHeight)
                    .glassEffect(.regular.interactive(), in: .capsule)
                } else {
                    Button {
                        isMoreMenuPresented.toggle()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(width: ChatComposerView.fieldHeight, height: ChatComposerView.fieldHeight)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .onHover { isHoveringMoreArea = $0 }
                    .help("更多 (⌘K)")
                }
            }
        }
        .padding(.top, ChatComposerView.verticalEdgeInset)
        .padding(.horizontal, ChatComposerView.horizontalEdgeInset)
        .ignoresSafeArea(.container, edges: .top)
    }

    private func installMoreMenuDismissMonitor() {
        removeMoreMenuDismissMonitor()
        moreMenuDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            if !isHoveringMoreArea {
                Task { @MainActor in isMoreMenuPresented = false }
            }
            return event
        }
    }

    private func removeMoreMenuDismissMonitor() {
        if let monitor = moreMenuDismissMonitor {
            NSEvent.removeMonitor(monitor)
            moreMenuDismissMonitor = nil
        }
    }
}

private func revealWorkspace(_ bot: Bot) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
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

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：单击切换当前 Bot，双击打开该 Bot 独立窗口，底部标准原生 Liquid Glass「+」新建按钮
private struct BotRail: View {
    @Bindable var state: AppState
    let onOpenBotWindow: (Bot) -> Void
    let onRequestDelete: (Bot) -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static let avatarSize: CGFloat = 50

    @State private var isNewBotPopoverPresented = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                ForEach(state.bots) { bot in
                    Button {
                        if NSApp.currentEvent?.clickCount == 2 {
                            onOpenBotWindow(bot)
                        } else {
                            state.selectBot(bot)
                        }
                    } label: {
                        SidebarBotItem(
                            bot: bot,
                            state: state.status(of: bot).state,
                            isSelected: bot.id == state.selectedBot?.id
                        )
                    }
                    .buttonStyle(.plain)
                    .help(shortcutHelp(for: bot))
                    .contextMenu {
                        Button("在新窗口中打开", systemImage: "macwindow.badge.plus") { onOpenBotWindow(bot) }
                        Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                        Button("在访达中显示目录", systemImage: "folder") { revealWorkspace(bot) }
                        if !bot.isLead {
                            Button("设为 Lead", systemImage: "star") { state.makeLead(bot) }
                            Divider()
                            Button("删除 Bot…", systemImage: "trash", role: .destructive) { onRequestDelete(bot) }
                        }
                    }
                }

                GlassEffectContainer {
                    Button {
                        isNewBotPopoverPresented.toggle()
                    } label: {
                        Image(systemName: "plus")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(width: Self.avatarSize, height: Self.avatarSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .help("新建 Bot")
                    .popover(
                        isPresented: $isNewBotPopoverPresented,
                        attachmentAnchor: .rect(.bounds),
                        arrowEdge: .trailing
                    ) {
                        NewBotAgentPopover(agents: state.agents) { agent in
                            isNewBotPopoverPresented = false
                            state.createBot(agent: agent)
                        }
                    }
                }
                .padding(.top, 2)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private func shortcutHelp(for bot: Bot) -> String {
        if let index = state.bots.firstIndex(where: { $0.id == bot.id }), index < 9 {
            return "\(bot.name)（⌘\(index + 1)）"
        }
        return bot.name
    }
}

/// 头像栏中的一项：头像 + 状态圆点（层级高于选中描边），选中时外圈强调色描边
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let isSelected: Bool

    private static let ringWidth: CGFloat = 2
    private static let ringGap: CGFloat = 2
    static let ringInset: CGFloat = ringWidth + ringGap

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        BotAvatar(bot: bot, size: size)
            .padding(Self.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(BrandTheme.accent, lineWidth: Self.ringWidth)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size)
                    .offset(x: -1, y: -1)
            }
            .contentShape(Circle())
    }
}

/// 新建 Bot 弹出菜单：仅列出本机已安装的 Agent（带各自品牌 Logo）
private struct NewBotAgentPopover: View {
    let agents: [ExternalAgent]
    let onSelect: (ExternalAgent) -> Void

    private var installedAgents: [ExternalAgent] {
        agents.filter(\.isInstalled)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("新建 Bot")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 4)
                .padding(.bottom, 4)

            if installedAgents.isEmpty {
                Text("未检测到可用 Agent")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            } else {
                ForEach(installedAgents) { agent in
                    AgentPopoverRow(agent: agent) { onSelect(agent) }
                }
            }
        }
        .padding(6)
        .frame(minWidth: 180)
    }
}

private struct AgentPopoverRow: View {
    let agent: ExternalAgent
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AgentBrandIcon(agent: agent, size: 22)
                Text(agent.name)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isHovering ? Color.primary.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

// MARK: - 顶部当前 Bot 信息

/// 工具栏居中的当前 Bot 胶囊内容：头像（右下角状态徽标）+ 名称
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?

    private static let avatarSize: CGFloat = 24

    var body: some View {
        HStack(spacing: 8) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize)
                }
            Text(bot.name)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.trailing, 4)
        .help([agentName, statusText].compactMap { $0 }.joined(separator: " · "))
    }

    private var statusText: String {
        switch status.state {
        case .working: return status.message ?? "正在处理"
        case .blocked: return "等待你处理"
        case .running: return "运行中"
        case .idle: return "空闲"
        case .offline: return "未启动"
        }
    }
}

// MARK: - 统一「更多」下拉菜单（主窗口与独立窗口共用，⌘K）

/// 顶部右侧下拉菜单：当前 Bot 操作（新窗口/主窗口、终端、访达、设为 Lead、删除）+ 新建 Bot + 应用设置，支持键盘 ↑↓↩ / Esc
private struct QuickCommandMenuPopover: View {
    @Bindable var state: AppState
    let targetBot: Bot?
    let isStandalone: Bool
    let onClose: () -> Void
    let onOpenBotWindow: (Bot) -> Void
    let onFocusInMainWindow: (Bot) -> Void
    let onRequestDelete: (Bot) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    @State private var isNewBotExpanded = false
    @State private var highlightedIndex: Int = 0
    @State private var keyMonitor: Any?

    private enum Entry: Identifiable {
        case openStandalone(Bot)
        case focusInMain(Bot)
        case openTerminal(Bot)
        case revealWorkspace(Bot)
        case makeLead(Bot)
        case toggleNewBot
        case createAgent(ExternalAgent)
        case shortcuts
        case appSettings
        case deleteBot(Bot)

        var id: String {
            switch self {
            case .openStandalone(let bot): return "action-standalone-\(bot.id)"
            case .focusInMain(let bot): return "action-main-\(bot.id)"
            case .openTerminal(let bot): return "action-terminal-\(bot.id)"
            case .revealWorkspace(let bot): return "action-finder-\(bot.id)"
            case .makeLead(let bot): return "action-lead-\(bot.id)"
            case .toggleNewBot: return "action-new-bot"
            case .createAgent(let agent): return "create-agent-\(agent.id)"
            case .shortcuts: return "action-shortcuts"
            case .appSettings: return "action-app-settings"
            case .deleteBot(let bot): return "action-delete-\(bot.id)"
            }
        }
    }

    private var installedAgents: [ExternalAgent] {
        state.agents.filter(\.isInstalled)
    }

    private var allEntries: [Entry] {
        var items: [Entry] = []
        if let current = targetBot {
            items.append(isStandalone ? .focusInMain(current) : .openStandalone(current))
            items.append(.openTerminal(current))
            items.append(.revealWorkspace(current))
            if !current.isLead {
                items.append(.makeLead(current))
            }
        }
        items.append(.toggleNewBot)
        if isNewBotExpanded {
            items.append(contentsOf: installedAgents.map { .createAgent($0) })
        }
        items.append(.shortcuts)
        items.append(.appSettings)
        if let current = targetBot, !current.isLead {
            items.append(.deleteBot(current))
        }
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(allEntries.enumerated()), id: \.element.id) { index, entry in
                if case .toggleNewBot = entry, targetBot != nil {
                    Divider()
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                }
                if case .deleteBot = entry {
                    Divider()
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                }
                rowView(for: entry, index: index)
            }
            if isNewBotExpanded && installedAgents.isEmpty {
                Text("未检测到可用 Agent")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 34)
                    .padding(.vertical, 4)
            }
        }
        .padding(8)
        .frame(width: 244)
        .onAppear {
            highlightedIndex = 0
            installKeyMonitor()
        }
        .onDisappear { removeKeyMonitor() }
    }

    @ViewBuilder
    private func rowView(for entry: Entry, index: Int) -> some View {
        let isHighlighted = index == clampedIndex
        let highlightBg: Color = {
            if case .deleteBot = entry { return .red }
            return BrandTheme.accent
        }()
        Button {
            perform(entry)
        } label: {
            rowContent(for: entry, isHighlighted: isHighlighted)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    isHighlighted ? highlightBg : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { highlightedIndex = index }
        }
    }

    @ViewBuilder
    private func rowContent(for entry: Entry, isHighlighted: Bool) -> some View {
        let primaryStyle: AnyShapeStyle = isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.primary)
        let secondaryStyle: AnyShapeStyle = isHighlighted ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary)

        switch entry {
        case .openStandalone:
            actionRow(symbol: "macwindow.badge.plus", title: "在新窗口中打开", shortcut: "⇧⌘N", primary: primaryStyle, secondary: secondaryStyle)

        case .focusInMain:
            actionRow(symbol: "macwindow", title: "在主窗口中打开", shortcut: "⇧⌘N", primary: primaryStyle, secondary: secondaryStyle)

        case .openTerminal:
            actionRow(symbol: "terminal", title: "在终端中打开会话", shortcut: "⌘T", primary: primaryStyle, secondary: secondaryStyle)

        case .revealWorkspace:
            actionRow(symbol: "folder", title: "在访达中显示目录", shortcut: "⌥⌘R", primary: primaryStyle, secondary: secondaryStyle)

        case .makeLead:
            actionRow(symbol: "star", title: "设为 Lead", shortcut: nil, primary: primaryStyle, secondary: secondaryStyle)

        case .toggleNewBot:
            HStack(spacing: 8) {
                Image(systemName: "plus.circle")
                    .frame(width: 20)
                    .foregroundStyle(secondaryStyle)
                Text("新建 Bot")
                    .font(.body)
                    .foregroundStyle(primaryStyle)
                Spacer(minLength: 6)
                Image(systemName: isNewBotExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(secondaryStyle)
            }

        case .createAgent(let agent):
            HStack(spacing: 8) {
                AgentBrandIcon(agent: agent, size: 18)
                    .padding(.leading, 12)
                Text(agent.name)
                    .font(.callout)
                    .foregroundStyle(primaryStyle)
                    .lineLimit(1)
                Spacer(minLength: 6)
            }

        case .shortcuts:
            actionRow(symbol: "keyboard", title: "快捷键", shortcut: "⌘/", primary: primaryStyle, secondary: secondaryStyle)

        case .appSettings:
            actionRow(symbol: "gearshape", title: "应用设置…", shortcut: "⌘,", primary: primaryStyle, secondary: secondaryStyle)

        case .deleteBot:
            let dangerStyle: AnyShapeStyle = isHighlighted ? AnyShapeStyle(.white) : AnyShapeStyle(.red)
            actionRow(symbol: "trash", title: "删除 Bot…", shortcut: nil, primary: dangerStyle, secondary: dangerStyle)
        }
    }

    private func actionRow(
        symbol: String,
        title: String,
        shortcut: String?,
        primary: AnyShapeStyle,
        secondary: AnyShapeStyle
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .frame(width: 20)
                .foregroundStyle(secondary)
            Text(title)
                .font(.body)
                .foregroundStyle(primary)
                .lineLimit(1)
            Spacer(minLength: 6)
            if let shortcut {
                Text(shortcut)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(secondary)
            }
        }
    }

    private var clampedIndex: Int {
        guard !allEntries.isEmpty else { return 0 }
        return min(max(highlightedIndex, 0), allEntries.count - 1)
    }

    private func perform(_ entry: Entry) {
        switch entry {
        case .openStandalone(let bot):
            onOpenBotWindow(bot)
        case .focusInMain(let bot):
            onFocusInMainWindow(bot)
        case .openTerminal(let bot):
            onClose()
            state.openAttachInTerminal(for: bot)
        case .revealWorkspace(let bot):
            onClose()
            revealWorkspace(bot)
        case .makeLead(let bot):
            onClose()
            state.makeLead(bot)
        case .toggleNewBot:
            withAnimation(.snappy(duration: 0.18)) {
                isNewBotExpanded.toggle()
            }
        case .createAgent(let agent):
            onClose()
            state.createBot(agent: agent)
        case .shortcuts:
            onShowShortcuts()
        case .appSettings:
            onOpenSettings()
        case .deleteBot(let bot):
            onRequestDelete(bot)
        }
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let nav = KeyboardShortcutMatcher.listNavigation(for: event, acceptHorizontal: true) else {
                return event
            }
            let entries = allEntries
            let count = entries.count
            switch nav {
            case .moveUp:
                if count > 0 {
                    highlightedIndex = (clampedIndex - 1 + count) % count
                }
                return nil
            case .moveDown:
                if count > 0 {
                    highlightedIndex = (clampedIndex + 1) % count
                }
                return nil
            case .confirm:
                if entries.indices.contains(clampedIndex) {
                    perform(entries[clampedIndex])
                }
                return nil
            case .cancel:
                onClose()
                return nil
            case .expand:
                if entries.indices.contains(clampedIndex), case .toggleNewBot = entries[clampedIndex], !isNewBotExpanded {
                    withAnimation(.snappy(duration: 0.18)) { isNewBotExpanded = true }
                }
                return nil
            case .collapse:
                if isNewBotExpanded {
                    withAnimation(.snappy(duration: 0.18)) { isNewBotExpanded = false }
                }
                return nil
            }
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}

// MARK: - 快捷键一览纯展示弹窗（更多 → 快捷键 / ⌘/）

private struct ShortcutsReferenceSheet: View {
    let quickEntryDisplay: String
    let onClose: () -> Void

    private var sections: [ShortcutReferenceSection] {
        KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: quickEntryDisplay)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("快捷键")
                    .font(.headline)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭 (Esc)")
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(section.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)

                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                    HStack(spacing: 12) {
                                        Text(item.title)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: 12)
                                        HStack(spacing: 5) {
                                            ForEach(Array(item.shortcuts.enumerated()), id: \.offset) { idx, key in
                                                if idx > 0 {
                                                    Text("/")
                                                        .font(.caption2)
                                                        .foregroundStyle(.quaternary)
                                                }
                                                ShortcutKeycap(text: key)
                                            }
                                        }
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)

                                    if index < section.items.count - 1 {
                                        Divider()
                                            .padding(.leading, 12)
                                    }
                                }
                            }
                            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 440, height: 500)
        .background(.windowBackground)
    }
}

/// 原生 SF Pro 键帽胶囊（避免 SF Mono 拉伸空格/符号变形，对齐系统菜单快捷键排版）
private struct ShortcutKeycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(.caption, design: .default, weight: .medium).monospacedDigit())
            .tracking(0.4)
            .foregroundStyle(.primary.opacity(0.82))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
    }
}
