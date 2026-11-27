import AppKit
import AgentBotCore
import SwiftUI
import UniformTypeIdentifiers

/// 聊天主窗口：紧凑头像栏（可折叠）+ 对话，统一工具栏贯穿整个窗口
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onRegionScreenshot: () -> Void

    /// 头像栏宽度：头像居中后左缘与窗口红绿灯左缘对齐
    static let railWidth: CGFloat = 80

    @State private var isDropTargeted = false
    @AppStorage("chatRailVisible") private var isRailVisible = true

    private var bot: Bot? { state.selectedBot }

    var body: some View {
        HStack(spacing: 0) {
            if isRailVisible {
                BotRail(state: state, onOpenBotSettings: onOpenBotSettings)
                    .frame(width: Self.railWidth)
                    .transition(.move(edge: .leading).combined(with: .opacity))
                Divider()
            }
            detail
        }
        // 标题已由左上角 Bot 信息展示
        .toolbar(removing: .title)
        // 整个窗口为磨砂材质（窗口本身透明，见 FloatingPanel）
        .background {
            FrostedWindowBackground()
                .ignoresSafeArea()
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(2)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted, perform: handleDrop)
        .task { await state.refreshBotStates() }
    }

    @ViewBuilder
    private var detail: some View {
        if let bot {
            ChatTranscriptView(state: state, bot: bot) { text in
                onDismiss()
                state.pasteBackToLastApp(text)
            }
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ChatComposerView(state: state, bot: bot, onRegionScreenshot: onRegionScreenshot)
            }
            .navigationTitle(bot.name)
            .toolbar { detailToolbar(bot) }
        } else {
            ContentUnavailableView("没有 Bot", systemImage: "person.2")
                .navigationTitle("AgentBot")
        }
    }

    @ToolbarContentBuilder
    private func detailToolbar(_ bot: Bot) -> some ToolbarContent {
        // 居左：折叠头像栏
        ToolbarItem(placement: .navigation) {
            Button(isRailVisible ? "隐藏 Bot 列表" : "显示 Bot 列表", systemImage: "sidebar.left") {
                withAnimation(.snappy(duration: 0.25)) { isRailVisible.toggle() }
            }
            .keyboardShortcut("s", modifiers: [.control, .command])
            .help(isRailVisible ? "隐藏 Bot 列表（⌃⌘S）" : "显示 Bot 列表（⌃⌘S）")
        }
        // 居中：当前 Bot（头像 + 名称 + 状态徽标）
        ToolbarItem(placement: .principal) {
            Button { onOpenBotSettings(bot) } label: {
                BotSessionHeader(bot: bot, status: state.status(of: bot), agentName: state.agent(for: bot)?.name)
            }
            .help("Bot 信息")
        }
        // 居右：授权提醒与更多
        ToolbarItemGroup(placement: .primaryAction) {
            if !state.missingPermissions.isEmpty {
                Button("需要授权", systemImage: "exclamationmark.triangle", action: onShowPermissions)
                    .foregroundStyle(.orange)
                    .help("部分能力缺少系统权限，点击前往授权")
            }
            Menu("更多", systemImage: "ellipsis") {
                Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                Button("在访达中显示工作目录", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: bot.workspacePath)])
                }
                Divider()
                Button("设置…", systemImage: "gearshape", action: onOpenSettings)
                    .keyboardShortcut(",")
            }
            .menuIndicator(.hidden)
            .help("更多")
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        var handled = false
        for provider in providers {
            let type = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? UTType.fileURL : UTType.url
            guard provider.hasItemConformingToTypeIdentifier(type.identifier) else { continue }
            handled = true
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { item, _ in
                let url = (item as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) } ?? item as? URL
                guard let url else { return }
                Task { @MainActor in state.addDroppedURLs([url]) }
            }
        }
        return handled
    }
}

/// 窗口背后的磨砂模糊：文字清晰，随浅色 / 深色模式变化，窗口失去焦点时仍保持磨砂
private struct FrostedWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .underWindowBackground
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - 顶部 Bot 信息

/// 工具栏左侧的 Bot 信息：头像（右下角状态徽标）+ 名称；状态文字只在悬停提示与辅助功能中提供
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?

    /// 头像直径
    private static let avatarSize: CGFloat = 24
    /// 名称字号（工具栏标题）
    private static let nameFontSize: CGFloat = 13

    var body: some View {
        HStack(spacing: 8) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize)
                }
            Text(bot.name)
                .font(.system(size: Self.nameFontSize, weight: .semibold))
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

// MARK: - 头像栏

/// Bot 头像栏：只显示头像，选中项加强调色描边；末尾是同尺寸的「新建」按钮（先选 Agent，直接创建）
private struct BotRail: View {
    @Bindable var state: AppState
    let onOpenBotSettings: (Bot) -> Void

    /// 头像直径
    static let avatarSize: CGFloat = 40

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(state.bots) { bot in
                    Button { state.selectBot(bot) } label: {
                        SidebarBotItem(bot: bot, state: state.status(of: bot).state, isSelected: bot.id == state.selectedBot?.id)
                    }
                    .buttonStyle(.plain)
                    .help(shortcutHelp(for: bot))
                    .contextMenu {
                        Button("Bot 信息", systemImage: "info.circle") { onOpenBotSettings(bot) }
                        Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                    }
                }
                Menu {
                    NewBotAgentItems(agents: state.agents) { state.createBot(agent: $0) }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.avatarSize, height: Self.avatarSize)
                        .background(.fill.secondary, in: Circle())
                        .contentShape(Circle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .padding(SidebarBotItem.ringInset)
                .help("新建 Bot")
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private func shortcutHelp(for bot: Bot) -> String {
        guard let index = state.bots.firstIndex(where: { $0.id == bot.id }), index < 9 else { return bot.name }
        return "\(bot.name)（⌘\(index + 1)）"
    }
}

/// 头像栏中的一项：头像 + 状态圆点，选中时外圈强调色描边
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let isSelected: Bool

    /// 选中描边宽度
    private static let ringWidth: CGFloat = 2
    /// 描边与头像的间隙
    private static let ringGap: CGFloat = 2
    /// 头像外圈留给选中描边的空间
    static let ringInset: CGFloat = ringWidth + ringGap

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        BotAvatar(bot: bot, size: size)
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size)
            }
            .padding(Self.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(Color.accentColor, lineWidth: Self.ringWidth)
                }
            }
            .contentShape(Circle())
    }
}
