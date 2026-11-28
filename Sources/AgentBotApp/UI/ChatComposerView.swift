import AppKit
import AgentBotCore
import SwiftUI

/// 底部输入区：限制最宽宽度并居中，采用标准原生 Liquid Glass「+」（仿 Apple Messages 向上展开菜单）与垂直居中的玻璃发送按钮
struct ChatComposerView: View {
    @Bindable var state: AppState
    let bot: Bot?
    let onRegionScreenshot: () -> Void

    /// 宽屏下的输入框最大宽度（居中显示，避免过长）
    static let maxComposerWidth: CGFloat = 600
    /// 输入框单行高度（与左侧标准圆形玻璃「+」按钮等高，便于内部发送按钮精确上下居中）
    static let fieldHeight: CGFloat = 36
    /// 输入框圆角（单行时为胶囊）
    private static let fieldRadius: CGFloat = fieldHeight / 2
    /// 文本区单行高度（与 ChatComposerTextView.minHeight 一致，上下各留 5pt 居中）
    private static let textMinHeight: CGFloat = 26

    @State private var textHeight: CGFloat = textMinHeight
    @State private var isAddMenuPresented = false
    @State private var isHoveringAddArea = false
    @State private var addMenuDismissMonitor: Any?
    @State private var mentionSelectedIndex = 0
    @State private var suppressedMentionText: String?

    private var draftText: String {
        state.draftText(for: bot?.id)
    }

    private var draftBinding: Binding<String> {
        Binding(
            get: { state.draftText(for: bot?.id) },
            set: { state.setDraftText($0, for: bot?.id) }
        )
    }

    private var contextEnvelope: ContextEnvelope {
        state.contextEnvelope(for: bot?.id)
    }

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard suppressedMentionText != draftText else { return nil }
        return MentionParser.activeQuery(in: draftText)
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(state.buildMentionCatalog(for: bot), query: match.query)
    }

    private var pendingTask: DispatchTask? {
        guard let bot else { return nil }
        return state.tasks.first { $0.botId == bot.id && $0.status.isPending }
    }

    private var canSubmit: Bool {
        guard bot != nil, !state.isDispatching else { return false }
        return !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || contextEnvelope.hasPayload
    }

    var body: some View {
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
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .symbolRenderingMode(.multicolor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .glassEffect(.regular, in: .capsule)
            }

            if hasPendingContext {
                pendingContextRow
            }

            GlassEffectContainer(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    addButton
                    field
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isAddMenuPresented {
                    AddContextMenuPopover(
                        onScreenshot: {
                            closeAddMenu()
                            onRegionScreenshot()
                        },
                        onClipboard: {
                            closeAddMenu()
                            state.attachFromClipboard(for: bot?.id, includePlainText: true)
                        },
                        onSelection: {
                            closeAddMenu()
                            state.captureSelectionManually(for: bot?.id)
                        },
                        onReminders: {
                            closeAddMenu()
                            state.attachPendingReminders(for: bot?.id)
                        },
                        onCalendar: {
                            closeAddMenu()
                            state.attachUpcomingCalendarEvents(for: bot?.id)
                        },
                        onMention: {
                            closeAddMenu()
                            insertAtTrigger()
                        }
                    )
                    .padding(.bottom, Self.fieldHeight + 8)
                    .onHover { isHoveringAddArea = $0 }
                    .transition(.scale(scale: 0.92, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: isAddMenuPresented)
        }
        .frame(maxWidth: Self.maxComposerWidth)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .onChange(of: draftText) { _, newValue in
            if suppressedMentionText != newValue { suppressedMentionText = nil }
            mentionSelectedIndex = 0
        }
        .onChange(of: isAddMenuPresented) { _, open in
            if open {
                installAddMenuDismissMonitor()
            } else {
                removeAddMenuDismissMonitor()
            }
        }
        .onDisappear { removeAddMenuDismissMonitor() }
    }

    /// 标准原生圆形 Liquid Glass「+」按钮，点击向上展开并与按钮左对齐的仿 Apple Messages 上下文菜单
    private var addButton: some View {
        Button {
            isAddMenuPresented.toggle()
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .rotationEffect(.degrees(isAddMenuPresented ? 45 : 0))
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .frame(height: Self.fieldHeight)
        .onHover { isHoveringAddArea = $0 }
        .help("添加上下文")
    }

    private func closeAddMenu() {
        isAddMenuPresented = false
    }

    private func installAddMenuDismissMonitor() {
        removeAddMenuDismissMonitor()
        addMenuDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            if event.type == .keyDown {
                if event.keyCode == 53 { // Esc
                    Task { @MainActor in isAddMenuPresented = false }
                    return nil
                }
                return event
            }
            if !isHoveringAddArea {
                Task { @MainActor in isAddMenuPresented = false }
            }
            return event
        }
    }

    private func removeAddMenuDismissMonitor() {
        if let monitor = addMenuDismissMonitor {
            NSEvent.removeMonitor(monitor)
            addMenuDismissMonitor = nil
        }
    }

    /// 玻璃胶囊输入框 + 内部上下右边距一致（均为 5pt）的标准原生玻璃发送/停止按钮
    private var field: some View {
        HStack(alignment: .bottom, spacing: 6) {
            ChatComposerTextView(
                text: draftBinding,
                measuredHeight: $textHeight,
                placeholder: bot.map { "发消息给 \($0.name)" } ?? "请先新建 Bot",
                focusRevision: state.focusRevision(for: bot?.id),
                isMentionMenuOpen: activeMentionMatch != nil,
                mentionNames: state.knownMentionNames,
                onSubmit: submit,
                onMentionMoveUp: { shiftMention(-1) },
                onMentionMoveDown: { shiftMention(1) },
                onMentionConfirm: {
                    if !filteredMentions.isEmpty { applyMention(filteredMentions[clampedMentionIndex]) }
                },
                onMentionDismiss: { suppressedMentionText = draftText },
                onPasteMediaFromClipboard: { state.attachFromClipboard(for: bot?.id, includePlainText: false) }
            )
            .frame(height: max(textHeight, Self.textMinHeight))
            .padding(.vertical, (Self.fieldHeight - Self.textMinHeight) / 2)
            .padding(.leading, 14)

            // 按钮直径 26pt 放入 36pt 胶囊：上 5pt、下 5pt、右 5pt 完全一致且同心圆角对齐
            sendOrStopButton
                .frame(width: 26, height: 26)
                .frame(height: Self.fieldHeight)
                .padding(.trailing, 5)
        }
        .frame(minHeight: Self.fieldHeight)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Self.fieldRadius))
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
        if !canSubmit, let pendingTask {
            Button { state.cancelTask(pendingTask) } label: {
                Image(systemName: "stop.fill")
                    .font(.caption2.weight(.bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.regular)
            .help("停止等待回复")
        } else if canSubmit {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.glassProminent)
            .buttonBorderShape(.circle)
            .controlSize(.regular)
            .help("发送 (↩)")
        } else {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .controlSize(.regular)
            .disabled(true)
            .help("发送 (↩)")
        }
    }

    // MARK: - 待发送上下文

    private var hasPendingContext: Bool {
        contextEnvelope.hasPayload
            || state.isCapturingContext
            || state.isCapturingScreenshot
    }

    private var pendingContextRow: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if state.isCapturingContext || state.isCapturingScreenshot {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(state.isCapturingScreenshot ? "正在框选截图…" : "正在读取选中的文字…")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                    .glassEffect(.regular, in: .capsule)
                }
                ForEach(contextEnvelope.chips) { chip in
                    PendingContextChip(chip: chip) { remove(chip) }
                }
            }
            .padding(.horizontal, 1)
        }
        .scrollIndicators(.hidden)
    }

    private func remove(_ chip: ContextChip) {
        state.updateContext(for: bot?.id) { env in
            switch chip.id {
            case "selection": env.clearSelection()
            case "screenshot": env.clearScreenshot()
            default: env.attachments.removeAll { $0.id == chip.id }
            }
        }
    }

    // MARK: - `@` 菜单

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
        var current = draftText
        let needsSpace = !current.isEmpty && !current.hasSuffix(" ") && !current.hasSuffix("\n")
        current += needsSpace ? " @" : "@"
        state.setDraftText(current, for: bot?.id)
        suppressedMentionText = nil
        state.bumpFocus(for: bot?.id)
    }

    private func applyMention(_ item: MentionItem) {
        let match = activeMentionMatch
        mentionSelectedIndex = 0
        var current = draftText
        if let action = item.contextAction {
            if let match {
                current.removeSubrange(match.range)
                state.setDraftText(current, for: bot?.id)
            }
            switch action {
            case .regionScreenshot: onRegionScreenshot()
            case .clipboard: state.attachFromClipboard(for: bot?.id, includePlainText: true)
            case .selection: state.captureSelectionManually(for: bot?.id)
            case .remindersPending: state.attachPendingReminders(for: bot?.id)
            case .calendarToday: state.attachUpcomingCalendarEvents(for: bot?.id)
            }
        } else {
            let token = "@\(item.referenceName ?? item.title) "
            if let match {
                current.replaceSubrange(match.range, with: token)
            } else {
                let needsSpace = !current.isEmpty && !current.hasSuffix(" ") && !current.hasSuffix("\n")
                current += (needsSpace ? " " : "") + token
            }
            state.setDraftText(current, for: bot?.id)
        }
        state.bumpFocus(for: bot?.id)
    }

    private func submit() {
        guard canSubmit else { return }
        state.dispatchDraft(for: bot)
    }
}

/// 仿 Apple Messages 向上展开的「+」上下文菜单：彩色圆形图标 + 清晰动作项
private struct AddContextMenuPopover: View {
    let onScreenshot: () -> Void
    let onClipboard: () -> Void
    let onSelection: () -> Void
    let onReminders: () -> Void
    let onCalendar: () -> Void
    let onMention: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            AddContextMenuRow(symbol: "crop", color: .indigo, title: "框选截图", action: onScreenshot)
            AddContextMenuRow(symbol: "doc.on.clipboard", color: .blue, title: "附上剪贴板", action: onClipboard)
            AddContextMenuRow(symbol: "text.quote", color: .orange, title: "附上选中的文字", action: onSelection)
            Divider()
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
            AddContextMenuRow(symbol: "checklist", color: .green, title: "附上待办提醒", action: onReminders)
            AddContextMenuRow(symbol: "calendar", color: .red, title: "附上近期日程", action: onCalendar)
            Divider()
                .padding(.vertical, 4)
                .padding(.horizontal, 6)
            AddContextMenuRow(symbol: "at", color: .purple, title: "技能、工具与 Bot…", action: onMention)
        }
        .padding(8)
        .frame(width: 210)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

private struct AddContextMenuRow: View {
    let symbol: String
    let color: Color
    let title: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(color.gradient, in: Circle())
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isHovering ? Color.primary.opacity(0.08) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// 待发送上下文标签（可移除）
private struct PendingContextChip: View {
    let chip: ContextChip
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Label(chip.title, systemImage: chip.symbol)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200)
            Button("移除", systemImage: "xmark.circle.fill", action: onRemove)
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
        }
        .font(.caption)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 24)
        .glassEffect(.regular, in: .capsule)
        .help(chip.detail ?? chip.title)
    }
}

/// `@` 能力列表：按分类分组，选中行使用强调色（与系统菜单一致）
private struct MentionMenuView: View {
    let items: [MentionItem]
    let selectedIndex: Int
    let onHover: (Int) -> Void
    let onSelect: (MentionItem) -> Void

    private static let maxHeight: CGFloat = 280
    private static let rowHeight: CGFloat = 28
    private static let cornerRadius: CGFloat = 14

    var body: some View {
        Group {
            if items.isEmpty {
                Text("没有匹配的能力")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .frame(height: 40)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                if index == 0 || items[index - 1].category != item.category {
                                    Text(item.category.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.top, index == 0 ? 2 : 8)
                                        .padding(.bottom, 2)
                                }
                                row(item, selected: index == selectedIndex)
                                    .id(index)
                                    .onHover { if $0 { onHover(index) } }
                                    .onTapGesture { onSelect(item) }
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: Self.maxHeight)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: selectedIndex) { _, index in proxy.scrollTo(index) }
                }
            }
        }
        .glassEffect(.regular, in: .rect(cornerRadius: Self.cornerRadius))
    }

    private func row(_ item: MentionItem, selected: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: item.symbol)
                .frame(width: 18)
                .foregroundStyle(selected ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
            Text(item.title)
                .foregroundStyle(selected ? .white : .primary)
            Text(item.isAvailable ? item.subtitle : (item.unavailableReason ?? item.subtitle))
                .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.secondary))
                .lineLimit(1)
            Spacer(minLength: 8)
            if !item.isAvailable {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(selected ? AnyShapeStyle(.white.opacity(0.8)) : AnyShapeStyle(.tertiary))
            }
        }
        .padding(.horizontal, 8)
        .frame(height: Self.rowHeight)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.accentColor)
            }
        }
        .contentShape(Rectangle())
    }
}
