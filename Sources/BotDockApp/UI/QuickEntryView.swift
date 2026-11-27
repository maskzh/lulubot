import AppKit
import BotDockCore
import SwiftUI
import UniformTypeIdentifiers

/// 聊天主窗口：标准 NavigationSplitView（侧边栏会话列表 + 对话）与统一工具栏
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onRegionScreenshot: () -> Void

    @State private var isDropTargeted = false

    private var bot: Bot? { state.selectedBot }

    var body: some View {
        NavigationSplitView {
            ConversationSidebar(state: state, onOpenBotSettings: onOpenBotSettings)
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            detail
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
            .navigationSubtitle(subtitle(for: bot))
            .toolbar { detailToolbar(bot) }
        } else {
            ContentUnavailableView {
                Label("没有 Bot", systemImage: "person.2")
            } description: {
                Text("选择一个 Agent，Bot 会通过对话完成创建。")
            } actions: {
                Menu("新建 Bot") { NewBotMenuItems(state: state) }
                    .fixedSize()
            }
            .navigationTitle("BotDock")
        }
    }

    private func subtitle(for bot: Bot) -> String {
        if bot.isOnboarding { return "正在通过对话创建" }
        let runtime = state.botStates[bot.id] ?? .offline
        return "\(bot.engine.displayName) · \(runtime.title)"
    }

    @ToolbarContentBuilder
    private func detailToolbar(_ bot: Bot) -> some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if !state.missingPermissions.isEmpty {
                Button("需要授权", systemImage: "exclamationmark.triangle.fill", action: onShowPermissions)
                    .symbolRenderingMode(.multicolor)
                    .help("部分能力缺少系统权限，点击前往授权")
            }
            Button("Bot 信息", systemImage: "info.circle") { onOpenBotSettings(bot) }
                .help("Bot 信息")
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

// MARK: - 侧边栏

/// 会话列表：头像 + 名称 + 时间 + 最近一条消息预览（对齐「信息」）
private struct ConversationSidebar: View {
    @Bindable var state: AppState
    let onOpenBotSettings: (Bot) -> Void

    private var selection: Binding<String?> {
        Binding(
            get: { state.selectedBot?.id },
            set: { newId in
                guard let newId, newId != state.selectedBotId else { return }
                state.selectedBotId = newId
                state.statusBanner = nil
                state.panelFocusRevision += 1
            }
        )
    }

    var body: some View {
        List(selection: selection) {
            ForEach(state.bots) { bot in
                ConversationRow(
                    bot: bot,
                    runtime: state.botStates[bot.id] ?? .offline,
                    latest: state.latestTask(for: bot.id)
                )
                .tag(bot.id)
                .contextMenu {
                    Button("Bot 信息", systemImage: "info.circle") { onOpenBotSettings(bot) }
                    Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                }
            }
        }
        .listStyle(.sidebar)
        .toolbar {
            ToolbarItem {
                Menu("新建 Bot", systemImage: "square.and.pencil") {
                    NewBotMenuItems(state: state)
                }
                .menuIndicator(.hidden)
                .help("新建 Bot")
            }
        }
    }
}

struct ConversationRow: View {
    let bot: Bot
    let runtime: BotRuntimeState
    let latest: DispatchTask?

    /// 侧边栏头像直径
    private static let avatarSize: CGFloat = 32

    var body: some View {
        HStack(spacing: 10) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: runtime, avatarSize: Self.avatarSize)
                }
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(bot.name)
                        .font(.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let latest {
                        Text(ChatTimeFormat.short(latest.completedAt ?? latest.createdAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    private var preview: String {
        if bot.isOnboarding, latest == nil { return "正在通过对话创建" }
        guard let latest else { return bot.summary ?? "暂无消息" }
        switch latest.status {
        case .queued, .running: return "正在思考…"
        case .failed: return "发送失败"
        case .cancelled: return "已停止等待"
        case .completed:
            return Self.plainPreview(latest.resultSummary ?? latest.userFacingPrompt)
        }
    }

    /// 去掉 Markdown 标记并压成一行
    private static func plainPreview(_ markdown: String) -> String {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let plain = (try? AttributedString(markdown: markdown, options: options)).map { String($0.characters) } ?? markdown
        return plain
            .replacingOccurrences(of: #"(?m)^```.*$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?m)^\s*(#{1,6}|[-*+>]|\d+\.)\s+"#, with: "", options: .regularExpression)
            .split(whereSeparator: \.isNewline)
            .joined(separator: " ")
    }
}
