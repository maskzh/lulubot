import AppKit
import AgentBotCore
import SwiftUI
import UniformTypeIdentifiers

/// 聊天主窗口：标准 NavigationSplitView（Bot 头像栏 + 对话）与统一工具栏
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onRegionScreenshot: () -> Void

    /// 头像栏宽度（头像 36 + 两侧留白，并容纳窗口左上角的红绿灯）
    private static let sidebarWidth: CGFloat = 76

    @State private var isDropTargeted = false

    private var bot: Bot? { state.selectedBot }

    var body: some View {
        NavigationSplitView {
            BotRail(state: state, onOpenBotSettings: onOpenBotSettings)
                .navigationSplitViewColumnWidth(Self.sidebarWidth)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            detail
                // 标题已由左上角 Bot 信息展示；SwiftUI 切换 Bot 时会重新显示窗口标题
                .toolbar(removing: .title)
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
        ToolbarItem(placement: .navigation) {
            Button { onOpenBotSettings(bot) } label: {
                BotSessionHeader(bot: bot, status: state.status(of: bot), agentName: state.agent(for: bot)?.name)
            }
            .help("Bot 信息")
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if !state.missingPermissions.isEmpty {
                Button("需要授权", systemImage: "exclamationmark.triangle.fill", action: onShowPermissions)
                    .symbolRenderingMode(.multicolor)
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

// MARK: - 顶部 Bot 信息

/// 工具栏左侧的 Bot 信息：头像 + 名称 + herdr 会话状态（处理中显示进度，等待处理时提示）
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?

    /// 头像直径
    private static let avatarSize: CGFloat = 26

    var body: some View {
        HStack(spacing: 8) {
            BotAvatar(bot: bot, size: Self.avatarSize)
            VStack(alignment: .leading, spacing: 0) {
                Text(bot.name)
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if status.state == .working || status.state == .running {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(status.state.color).frame(width: 6, height: 6)
                    }
                    Text(statusText)
                        .font(.caption)
                        .foregroundStyle(status.state == .blocked ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(.leading, 2)
        .padding(.trailing, 6)
        .help([agentName, status.message].compactMap { $0 }.joined(separator: " · "))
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

/// Bot 头像栏：只显示头像，选中项加强调色描边；末尾是同尺寸的「新建」按钮（交给 lead 对话创建）
private struct BotRail: View {
    @Bindable var state: AppState
    let onOpenBotSettings: (Bot) -> Void

    /// 头像直径
    static let avatarSize: CGFloat = 36

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(state.bots) { bot in
                    Button { select(bot) } label: {
                        SidebarBotItem(bot: bot, state: state.status(of: bot).state, isSelected: bot.id == state.selectedBot?.id)
                    }
                    .buttonStyle(.plain)
                    .help(bot.name)
                    .contextMenu {
                        Button("Bot 信息", systemImage: "info.circle") { onOpenBotSettings(bot) }
                        Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                    }
                }
                Button { state.startBotCreationWithLead() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: Self.avatarSize, height: Self.avatarSize)
                        .background(.fill.secondary, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .disabled(state.leadBot == nil)
                .help("新建 Bot（由 \(state.leadBot?.name ?? "lead") 通过对话完成）")
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
    }

    private func select(_ bot: Bot) {
        guard bot.id != state.selectedBotId else { return }
        state.selectedBotId = bot.id
        state.statusBanner = nil
        state.panelFocusRevision += 1
    }
}

/// 头像栏中的一项：头像 + 状态圆点，选中时外圈强调色描边
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let isSelected: Bool

    /// 选中描边宽度
    private static let ringWidth: CGFloat = 2.5
    /// 描边与头像的间隙
    private static let ringGap: CGFloat = 2.5

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        BotAvatar(bot: bot, size: size)
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size)
            }
            .padding(Self.ringWidth + Self.ringGap)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(Color.accentColor, lineWidth: Self.ringWidth)
                }
            }
            .contentShape(Circle())
    }
}
