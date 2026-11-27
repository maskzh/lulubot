import AppKit
import AgentBotCore
import SwiftUI

/// 底部输入区：待发送上下文 + 「+」菜单 + 多行输入框 + 发送；`@` 时在上方弹出能力列表
struct ChatComposerView: View {
    @Bindable var state: AppState
    let bot: Bot?
    let onRegionScreenshot: () -> Void

    /// 输入框单行高度，「+」按钮与之等高以保证垂直居中
    static let fieldHeight: CGFloat = 30
    /// 输入框圆角（单行时为胶囊）
    private static let fieldRadius: CGFloat = fieldHeight / 2
    /// 文本区单行高度（输入框高度减去上下留白）
    private static let textMinHeight: CGFloat = 24
    /// 发送按钮直径
    private static let sendButtonSize: CGFloat = 22

    @State private var textHeight: CGFloat = textMinHeight
    @State private var mentionSelectedIndex = 0
    @State private var suppressedMentionText: String?

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard suppressedMentionText != state.draftPrompt else { return nil }
        return MentionParser.activeQuery(in: state.draftPrompt)
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(state.buildMentionCatalog(), query: match.query)
    }

    /// 当前 Bot 正在等待回复的任务
    private var pendingTask: DispatchTask? {
        guard let bot else { return nil }
        return state.tasks.first { $0.botId == bot.id && $0.status.isPending }
    }

    private var canSubmit: Bool {
        guard bot != nil, !state.isDispatching else { return false }
        return !state.draftPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || state.currentContext.hasPayload
            || !state.attachedMentions.isEmpty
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
                    addMenu
                    field
                }
            }
        }
        .frame(maxWidth: ChatTranscriptView.readableWidth)
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .onChange(of: state.draftPrompt) { _, newValue in
            if suppressedMentionText != newValue { suppressedMentionText = nil }
            mentionSelectedIndex = 0
        }
    }

    private var addMenu: some View {
        Menu {
            Button("框选截图", systemImage: "crop", action: onRegionScreenshot)
            Button("附上剪贴板", systemImage: "doc.on.clipboard") {
                state.attachFromClipboard(includePlainText: true)
            }
            Button("附上选中的文字", systemImage: "text.quote") {
                state.captureSelectionManually()
            }
            Divider()
            Button("技能与工具…", systemImage: "at", action: insertAtTrigger)
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .medium))
                .frame(width: Self.fieldHeight, height: Self.fieldHeight)
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .glassEffect(.regular.interactive(), in: .circle)
        .help("添加上下文")
    }

    private var field: some View {
        HStack(alignment: .bottom, spacing: 4) {
            ChatComposerTextView(
                text: $state.draftPrompt,
                measuredHeight: $textHeight,
                placeholder: bot.map { "发消息给 \($0.name)" } ?? "请先新建 Bot",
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
            .frame(height: max(textHeight, Self.textMinHeight))
            .padding(.vertical, (Self.fieldHeight - Self.textMinHeight) / 2)
            .padding(.leading, 12)

            Group {
                // 等待回复且没有新输入时，发送按钮变为停止
                if !canSubmit, let pendingTask {
                    Button { state.cancelTask(pendingTask) } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: Self.sendButtonSize))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.primary)
                    }
                    .help("停止等待回复")
                } else {
                    Button(action: submit) {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: Self.sendButtonSize))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, canSubmit ? Color.accentColor : Color(nsColor: .tertiaryLabelColor))
                    }
                    .disabled(!canSubmit)
                    .help("发送")
                }
            }
            .buttonStyle(.plain)
            .padding(.trailing, (Self.fieldHeight - Self.sendButtonSize) / 2)
            .padding(.bottom, (Self.fieldHeight - Self.sendButtonSize) / 2)
        }
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Self.fieldRadius))
    }

    // MARK: - 待发送上下文

    private var hasPendingContext: Bool {
        state.currentContext.hasPayload
            || !state.attachedMentions.isEmpty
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
                ForEach(state.currentContext.chips) { chip in
                    PendingContextChip(chip: chip) { remove(chip) }
                }
                ForEach(state.attachedMentions) { mention in
                    PendingContextChip(chip: ContextChip(id: mention.id, symbol: mention.symbol, title: mention.title)) {
                        state.removeMentionReference(id: mention.id)
                    }
                }
            }
            .padding(.horizontal, 1)
        }
        .scrollIndicators(.hidden)
    }

    private func remove(_ chip: ContextChip) {
        switch chip.id {
        case "selection": state.currentContext.clearSelection()
        case "screenshot": state.currentContext.clearScreenshot()
        default: state.currentContext.attachments.removeAll { $0.id == chip.id }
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

    /// 列表最大高度
    private static let maxHeight: CGFloat = 280
    /// 单行高度
    private static let rowHeight: CGFloat = 28
    /// 容器圆角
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
