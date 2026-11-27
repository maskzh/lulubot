import AppKit
import BotDockCore
import SwiftUI
import UniformTypeIdentifiers

/// 精简原生聊天主视图：标准 NavigationSplitView + 原生 Toolbar + safeAreaInset 底部输入栏
struct QuickEntryView: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void
    let onOpenBotSettings: (Bot) -> Void
    let onShowPermissions: () -> Void
    let onOpenSettings: () -> Void
    let onRegionScreenshot: () -> Void

    private static let sidebarWidth: CGFloat = 76
    private static let bottomAnchorId = "chat-bottom-anchor"

    @State private var isDropTargeted = false
    @State private var composerHeight: CGFloat = 24
    @State private var mentionSelectedIndex = 0
    @State private var suppressedMentionText: String?

    private var bot: Bot? { state.selectedBot }
    private var botTasks: [DispatchTask] { state.currentBotTasks }

    private var botSelectionBinding: Binding<String?> {
        Binding(
            get: { state.selectedBotId },
            set: { newId in
                guard let newId, newId != state.selectedBotId else { return }
                state.selectedBotId = newId
                state.panelFocusRevision += 1
            }
        )
    }

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard suppressedMentionText != state.draftPrompt else { return nil }
        return MentionParser.activeQuery(in: state.draftPrompt)
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(state.buildMentionCatalog(), query: match.query)
    }

    private var canSubmit: Bool {
        guard bot != nil, !state.isDispatching else { return false }
        return !state.draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || state.currentContext.hasPayload
            || !state.attachedMentions.isEmpty
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            sidebar
                .navigationSplitViewColumnWidth(min: Self.sidebarWidth, ideal: Self.sidebarWidth, max: Self.sidebarWidth)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            chatDetail
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(4)
            }
        }
        .onDrop(of: [.fileURL, .url], isTargeted: $isDropTargeted, perform: handleDrop)
        .onChange(of: state.draftPrompt) { _, newValue in
            if suppressedMentionText != newValue { suppressedMentionText = nil }
            mentionSelectedIndex = 0
        }
        .task { await state.refreshBotStates() }
    }

    // MARK: - 左侧 Bots 窄栏

    private var sidebar: some View {
        List(selection: botSelectionBinding) {
            ForEach(state.bots) { item in
                let selected = item.id == bot?.id
                let runtimeState = state.botStates[item.id] ?? .offline
                VStack(spacing: 4) {
                    ZStack(alignment: .bottomTrailing) {
                        BotAvatar(bot: item, size: 36)
                        if runtimeState == .working || runtimeState == .idle {
                            Circle()
                                .fill(runtimeState.color)
                                .frame(width: 9, height: 9)
                                .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
                        }
                    }
                    Text(item.name)
                        .font(.system(size: 10, weight: selected ? .semibold : .regular))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture().onEnded {
                    if selected { onOpenBotSettings(item) }
                })
                .contextMenu {
                    Button("Bot 设置…", systemImage: "person.crop.circle") { onOpenBotSettings(item) }
                    Button("打开终端", systemImage: "terminal") { state.openAttachInTerminal(for: item) }
                }
                .tag(item.id)
                .listRowInsets(EdgeInsets(top: 4, leading: 6, bottom: 4, trailing: 6))
            }
        }
        .listStyle(.sidebar)
        .scrollIndicators(.hidden)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            GlassEffectContainer(spacing: 10) {
                VStack(spacing: 10) {
                    Menu {
                        NewBotMenuItems(state: state)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("新建 Bot")

                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .help("设置 (⌘,)")
                }
            }
            .padding(.vertical, 10)
        }
    }

    // MARK: - 右侧主对话区

    private var chatDetail: some View {
        messagesArea
            .scrollEdgeEffectStyle(.soft, for: .all)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerArea
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    if let bot {
                        Button {
                            onOpenBotSettings(bot)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill((state.botStates[bot.id] ?? .idle).color)
                                    .frame(width: 7, height: 7)
                                Text(bot.name)
                                    .font(.headline)
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 4)
                        }
                        .help("打开「\(bot.name)」设置")
                    }
                }

                ToolbarSpacer(.flexible)

                ToolbarItemGroup(placement: .primaryAction) {
                    if !state.missingPermissions.isEmpty {
                        Button(action: onShowPermissions) {
                            Label("授权", systemImage: "lock.shield.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    if let bot {
                        Button {
                            state.openAttachInTerminal(for: bot)
                        } label: {
                            Image(systemName: "terminal")
                        }
                        .help("在终端中打开会话")
                    }
                }
            }
    }

    @ViewBuilder
    private var messagesArea: some View {
        if botTasks.isEmpty {
            ContentUnavailableView {
                if let bot {
                    Label {
                        Text(bot.name)
                    } icon: {
                        BotAvatar(bot: bot, size: 48)
                    }
                }
            } description: {
                Text(bot?.summary ?? "输入消息开始对话，或键入 @ 呼出截图、剪贴板、选中文本与技能")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(botTasks) { task in
                            messageTurn(task, isLatest: task.id == botTasks.last?.id)
                                .id(task.id)
                        }
                        Color.clear.frame(height: 4).id(Self.bottomAnchorId)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .onAppear { proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom) }
                .onChange(of: botTasks.last?.id) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom) }
                }
                .onChange(of: botTasks.last?.resultSummary) { _, _ in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder
    private func messageTurn(_ task: DispatchTask, isLatest: Bool) -> some View {
        if !task.prompt.isEmpty {
            HStack {
                Spacer(minLength: 80)
                Text(task.prompt)
                    .font(.body)
                    .foregroundStyle(.white)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }

        HStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if task.status == .running || task.status == .queued {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("思考中…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                } else if task.status == .failed, let err = task.errorMessage, !err.isEmpty {
                    Label(err, systemImage: "exclamationmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .padding(10)
                        .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else if let summary = task.resultSummary, !summary.isEmpty {
                    Text(renderedMarkdown(summary))
                        .font(.body)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))

                    if isLatest {
                        HStack(spacing: 12) {
                            Button("复制", systemImage: "doc.on.doc") { state.copyText(summary) }
                            Button("粘贴回原窗口", systemImage: "arrow.uturn.backward") {
                                onDismiss()
                                state.pasteBackToLastApp(summary)
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    }
                }
            }
            Spacer(minLength: 64)
        }
    }

    // MARK: - 底部输入与 `@` 菜单

    private var composerArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if activeMentionMatch != nil {
                MentionMenuView(
                    items: filteredMentions,
                    selectedIndex: clampedMentionIndex,
                    onHover: { mentionSelectedIndex = $0 },
                    onSelect: applyMention
                )
            }

            if let banner = state.statusBanner {
                Label(banner, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
            }

            if hasContextChips {
                contextChipsRow
            }

            GlassEffectContainer(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    Menu {
                        Button("框选截图 + OCR", systemImage: "crop", action: onRegionScreenshot)
                        Button("读取剪贴板", systemImage: "doc.on.clipboard") {
                            state.attachFromClipboard(includePlainText: true)
                        }
                        Button("读取当前选中文字", systemImage: "text.quote") {
                            state.captureSelectionManually()
                        }
                        Divider()
                        Button("输入 @ 呼出技能与工具…", systemImage: "at", action: insertAtTrigger)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .controlSize(.large)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    HStack(alignment: .bottom, spacing: 6) {
                        ChatComposerTextView(
                            text: $state.draftPrompt,
                            measuredHeight: $composerHeight,
                            placeholder: bot.map { "发消息给 \($0.name)…（输入 @ 呼出能力）" } ?? "请先新建 Bot",
                            focusRevision: state.panelFocusRevision,
                            isMentionMenuOpen: activeMentionMatch != nil,
                            onSubmit: submit,
                            onMentionMoveUp: { shiftMention(-1) },
                            onMentionMoveDown: { shiftMention(1) },
                            onMentionConfirm: {
                                if !filteredMentions.isEmpty { applyMention(filteredMentions[clampedMentionIndex]) }
                            },
                            onMentionDismiss: { suppressedMentionText = state.draftPrompt },
                            onPasteMediaFromClipboard: { state.attachFromClipboard(includePlainText: false) }
                        )
                        .frame(height: max(composerHeight, 24))
                        .padding(.vertical, 5)
                        .padding(.leading, 12)

                        Button(action: submit) {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 24))
                                .foregroundStyle(canSubmit ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                        }
                        .buttonStyle(.plain)
                        .disabled(!canSubmit)
                        .padding(.trailing, 5)
                        .padding(.bottom, 5)
                    }
                    .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 19))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private var hasContextChips: Bool {
        state.currentContext.hasPayload
            || !state.attachedMentions.isEmpty
            || state.isCapturingContext
            || state.isCapturingScreenshot
    }

    private var contextChipsRow: some View {
        let ctx = state.currentContext
        return ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if state.isCapturingContext || state.isCapturingScreenshot {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text(state.isCapturingScreenshot ? "框选截图中…" : "读取选中文字…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
                }

                if ctx.screenshotTempPath != nil {
                    let label = ctx.screenshotOCRText.map { "框选截图 · \($0.count)字" } ?? "框选截图"
                    chip(icon: "crop", title: label) { state.currentContext.clearScreenshot() }
                }

                if let selected = ctx.selectedText, !selected.isEmpty {
                    chip(icon: "text.quote", title: "选中文本 (\(selected.count)字)") {
                        state.currentContext.clearSelection()
                    }
                }

                ForEach(ctx.attachments) { item in
                    chip(icon: item.kind == .image ? "photo" : (item.kind == .url ? "link" : "doc"), title: item.displayName) {
                        state.currentContext.attachments.removeAll { $0.id == item.id }
                    }
                }

                ForEach(state.attachedMentions) { mention in
                    chip(icon: mention.symbol, title: "@\(mention.title)") {
                        state.removeMentionReference(id: mention.id)
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func chip(icon: String, title: String, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: - 交互动作

    private var clampedMentionIndex: Int {
        guard !filteredMentions.isEmpty else { return 0 }
        return min(max(mentionSelectedIndex, 0), filteredMentions.count - 1)
    }

    private func shiftMention(_ delta: Int) {
        let count = filteredMentions.count
        guard count > 0 else { return }
        mentionSelectedIndex = (clampedMentionIndex + delta + count) % count
    }

    private func insertAtTrigger() {
        let needsSpace = !state.draftPrompt.isEmpty && !state.draftPrompt.hasSuffix(" ") && !state.draftPrompt.hasSuffix("\n")
        state.draftPrompt += needsSpace ? " @" : "@"
        suppressedMentionText = nil
        state.panelFocusRevision += 1
    }

    private func applyMention(_ item: MentionItem) {
        if let match = activeMentionMatch {
            state.draftPrompt.removeSubrange(match.range)
        }
        mentionSelectedIndex = 0
        if let action = item.contextAction {
            switch action {
            case .regionScreenshot: onRegionScreenshot()
            case .clipboard: state.attachFromClipboard(includePlainText: true)
            case .selection: state.captureSelectionManually()
            }
        } else {
            state.attachMentionReference(item)
        }
        state.panelFocusRevision += 1
    }

    private func submit() {
        guard canSubmit else { return }
        state.dispatchDraft()
    }

    private func renderedMarkdown(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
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

/// 精简版 `@` 候选浮层
private struct MentionMenuView: View {
    let items: [MentionItem]
    let selectedIndex: Int
    let onHover: (Int) -> Void
    let onSelect: (MentionItem) -> Void

    var body: some View {
        Group {
            if items.isEmpty {
                Text("未找到匹配的能力或技能")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(10)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                let selected = index == selectedIndex
                                HStack(spacing: 8) {
                                    Image(systemName: item.symbol)
                                        .frame(width: 20)
                                        .foregroundStyle(selected ? .white : (item.isAvailable ? Color.accentColor : .orange))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(item.title)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(selected ? .white : .primary)
                                        Text(item.isAvailable ? item.subtitle : (item.unavailableReason ?? item.subtitle))
                                            .font(.caption)
                                            .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Text(item.category.title)
                                        .font(.caption2)
                                        .foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    selected ? Color.accentColor : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                                .contentShape(Rectangle())
                                .id(index)
                                .onHover { if $0 { onHover(index) } }
                                .onTapGesture { onSelect(item) }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 260)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: selectedIndex) { _, idx in proxy.scrollTo(idx, anchor: .center) }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 14))
    }
}
