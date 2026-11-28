import AppKit
import AgentBotCore
import SwiftUI

/// 底部输入区：全部 `@` 上下文、附件、工具、技能与 Bot 均以原子化微胶囊直接内联在输入框中，零割裂
struct ChatComposerView: View {
    @Bindable var state: AppState
    let bot: Bot?
    let addMenuToggleTrigger: Int
    let onRegionScreenshot: () -> Void

    /// 宽屏下的输入框最大宽度（取 iPad / 对话阅读区宽度 720pt，常规桌面窗口铺满对齐边距）
    static let maxComposerWidth: CGFloat = 720
    /// 输入区与顶部按钮共用的窗口水平外边距（左右对齐）
    static let horizontalEdgeInset: CGFloat = 16
    /// 输入区与顶部按钮共用的窗口垂直外边距（顶底对齐）
    static let verticalEdgeInset: CGFloat = 14
    /// 输入框单行高度（与左侧标准圆形玻璃「+」按钮等高，便于内部发送按钮精确上下居中）
    static let fieldHeight: CGFloat = 36
    /// 输入框圆角（单行时为胶囊）
    private static let fieldRadius: CGFloat = fieldHeight / 2
    /// 文本区单行最小高度（上下各留 5pt 居中）
    private static let textMinHeight: CGFloat = 26

    @State private var textHeight: CGFloat = textMinHeight
    @State private var isAddMenuPresented = false
    @State private var addMenuSelectedIndex = 0
    @State private var isHoveringAddArea = false
    @State private var addMenuDismissMonitor: Any?
    @State private var mentionSelectedIndex = 0
    @State private var suppressedMentionKey: String?

    private var currentDraft: ComposerDraft {
        state.draft(for: bot?.id)
    }

    private var draftPlainKey: String {
        currentDraft.segments.plainText
    }

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard suppressedMentionKey != draftPlainKey else { return nil }
        return currentDraft.activeMentionQuery
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(state.buildMentionCatalog(for: bot), query: match.query)
    }

    private var pendingTask: DispatchTask? {
        guard let bot else { return nil }
        return state.tasks(for: bot.id).last(where: { $0.status.isPending })
    }

    private var canSubmit: Bool {
        guard bot != nil, !state.isDispatching else { return false }
        return currentDraft.segments.hasContent || state.contextEnvelope(for: bot?.id).hasPayload
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GlassEffectContainer(spacing: 8) {
                HStack(alignment: .bottom, spacing: 8) {
                    addButton
                    field
                }
            }
            .overlay(alignment: .bottom) {
                if let banner = state.statusBanner {
                    Button {
                        state.statusBanner = nil
                    } label: {
                        Label(banner, systemImage: "info.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .symbolRenderingMode(.hierarchical)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, Self.fieldHeight + 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if state.isCapturingContext || state.isCapturingScreenshot {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(state.isCapturingScreenshot ? "正在框选截图…" : "正在读取选中内容…")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, Self.fieldHeight + 10)
                    .transition(.opacity)
                }
            }
            .animation(.snappy(duration: 0.22), value: state.statusBanner)
            .animation(.snappy(duration: 0.2), value: state.isCapturingContext || state.isCapturingScreenshot)
            .overlay(alignment: .bottomLeading) {
                if isAddMenuPresented {
                    AddContextMenuPopover(
                        selectedIndex: addMenuSelectedIndex,
                        onHover: { addMenuSelectedIndex = $0 },
                        onSelect: performAddMenuItem
                    )
                    .padding(.bottom, Self.fieldHeight + 8)
                    .onHover { isHoveringAddArea = $0 }
                    .transition(.scale(scale: 0.92, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if activeMentionMatch != nil {
                    MentionMenuView(
                        items: filteredMentions,
                        bots: state.bots,
                        selectedIndex: clampedMentionIndex,
                        onHover: { mentionSelectedIndex = $0 },
                        onSelect: applyMention
                    )
                    .padding(.leading, Self.fieldHeight + 8)
                    .padding(.bottom, Self.fieldHeight + 8)
                    .transition(.scale(scale: 0.94, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .animation(ComposerPopoverStyle.openAnimation, value: isAddMenuPresented)
            .animation(ComposerPopoverStyle.openAnimation, value: activeMentionMatch != nil)
        }
        .frame(maxWidth: Self.maxComposerWidth)
        .padding(.horizontal, Self.horizontalEdgeInset)
        .padding(.top, 6)
        .padding(.bottom, Self.verticalEdgeInset)
        .frame(maxWidth: .infinity)
        .onChange(of: draftPlainKey) { _, newValue in
            if suppressedMentionKey != newValue { suppressedMentionKey = nil }
            mentionSelectedIndex = 0
            if activeMentionMatch != nil, isAddMenuPresented {
                closeAddMenu()
            }
        }
        .onChange(of: addMenuToggleTrigger) { _, _ in
            toggleAddMenu()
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

    /// 圆形 Liquid Glass「+」按钮：纯 SwiftUI 层承载交互玻璃，点击时 `+` 顺滑弹簧旋转变形为 `×`
    private var addButton: some View {
        Button {
            toggleAddMenu()
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .rotationEffect(.degrees(isAddMenuPresented ? 45 : 0))
                .scaleEffect(isAddMenuPresented ? 0.92 : 1.0)
                .animation(ComposerPopoverStyle.buttonMorphAnimation, value: isAddMenuPresented)
                .frame(width: Self.fieldHeight, height: Self.fieldHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .onHover { isHoveringAddArea = $0 }
        .help(isAddMenuPresented ? "关闭菜单 (Esc)" : "添加内容 (⌘U)")
    }

    private func toggleAddMenu() {
        withAnimation(ComposerPopoverStyle.buttonMorphAnimation) {
            isAddMenuPresented.toggle()
            if isAddMenuPresented {
                addMenuSelectedIndex = 0
                if activeMentionMatch != nil {
                    suppressedMentionKey = draftPlainKey
                }
            }
        }
    }

    private func closeAddMenu() {
        withAnimation(ComposerPopoverStyle.buttonMorphAnimation) {
            isAddMenuPresented = false
        }
    }

    private func performAddMenuItem(_ item: AddMenuItem) {
        closeAddMenu()
        switch item {
        case .screenshot:
            onRegionScreenshot()
        case .chooseFiles:
            state.chooseFilesToAttach(for: bot?.id)
        case .clipboard:
            state.attachFromClipboard(for: bot?.id, includePlainText: true)
        case .selection:
            state.captureSelectionManually(for: bot?.id)
        }
    }

    private func installAddMenuDismissMonitor() {
        removeAddMenuDismissMonitor()
        addMenuDismissMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { event in
            if event.type == .keyDown {
                guard let nav = KeyboardShortcutMatcher.listNavigation(for: event) else {
                    return event
                }
                let items = AddMenuItem.allCases
                let count = items.count
                switch nav {
                case .moveUp:
                    addMenuSelectedIndex = (addMenuSelectedIndex - 1 + count) % count
                    return nil
                case .moveDown:
                    addMenuSelectedIndex = (addMenuSelectedIndex + 1) % count
                    return nil
                case .confirm:
                    if items.indices.contains(addMenuSelectedIndex) {
                        performAddMenuItem(items[addMenuSelectedIndex])
                    }
                    return nil
                case .cancel:
                    closeAddMenu()
                    return nil
                case .expand, .collapse:
                    return event
                }
            }
            if !isHoveringAddArea {
                Task { @MainActor in closeAddMenu() }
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
                draft: currentDraft,
                measuredHeight: $textHeight,
                placeholder: bot.map { "发消息给 \($0.name)" } ?? "请先新建 Bot",
                focusRevision: state.focusRevision(for: bot?.id),
                isMentionMenuOpen: activeMentionMatch != nil,
                onSegmentsChanged: { segments in
                    state.syncDraftFromEditor(segments, for: bot?.id)
                },
                onSubmit: submit,
                onMentionMoveUp: { shiftMention(-1) },
                onMentionMoveDown: { shiftMention(1) },
                onMentionConfirm: {
                    if !filteredMentions.isEmpty { applyMention(filteredMentions[clampedMentionIndex]) }
                },
                onMentionDismiss: { suppressedMentionKey = draftPlainKey },
                onPasteMediaFromClipboard: { state.attachFromClipboard(for: bot?.id, includePlainText: false) },
                onDropFileURLs: { urls in
                    state.addDroppedURLs(urls, for: bot?.id)
                    state.bumpFocus(for: bot?.id)
                }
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
                    .foregroundStyle(.primary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .help("停止 (⌘.)")
        } else if canSubmit {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(BrandTheme.accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("发送 (↩)")
        } else {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 26, height: 26)
                    .background(.fill.tertiary, in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(true)
            .help("发送 (↩)")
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

    private func applyMention(_ item: MentionItem) {
        mentionSelectedIndex = 0
        state.insertInlineToken(InlineToken.fromMention(item), replacingActiveQuery: true, for: bot?.id)
        state.bumpFocus(for: bot?.id)
    }

    private func submit() {
        guard canSubmit else { return }
        state.dispatchDraft(for: bot)
    }
}

/// `+` 菜单与 `@` 菜单共享的浮层视觉规范（圆角、间距、圆形徽标与动画完全统一）
private enum ComposerPopoverStyle {
    static let cornerRadius: CGFloat = 16
    static let containerPadding: CGFloat = 8
    static let rowCornerRadius: CGFloat = 10
    static let rowHorizontalPadding: CGFloat = 8
    static let rowVerticalPadding: CGFloat = 6
    static let iconSize: CGFloat = 28
    static let iconTextSpacing: CGFloat = 10
    static let openAnimation: Animation = .spring(response: 0.28, dampingFraction: 0.8)
    static let buttonMorphAnimation: Animation = .spring(response: 0.32, dampingFraction: 0.68)
}

/// 统一的 28pt 圆形彩色图标徽标（`+` 与 `@` 浮层共用）
private struct ComposerPopoverBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: ComposerPopoverStyle.iconSize, height: ComposerPopoverStyle.iconSize)
            .background(color.gradient, in: Circle())
    }
}

/// `+` 菜单项枚举（菜单展示与键盘上下选择共用同一数据源）
private enum AddMenuItem: Int, CaseIterable, Identifiable {
    case screenshot
    case chooseFiles
    case clipboard
    case selection

    var id: Int { rawValue }

    var symbol: String {
        switch self {
        case .screenshot: return "crop"
        case .chooseFiles: return "doc"
        case .clipboard: return "doc.on.clipboard"
        case .selection: return "text.quote"
        }
    }

    var color: Color {
        switch self {
        case .screenshot: return .indigo
        case .chooseFiles: return .teal
        case .clipboard: return .blue
        case .selection: return .orange
        }
    }

    var title: String {
        switch self {
        case .screenshot: return "框选截图"
        case .chooseFiles: return "选择文件…"
        case .clipboard: return "剪贴板"
        case .selection: return "选中的文字"
        }
    }
}

/// 仿 Apple Messages 向上展开的「+」内容与附件菜单（职责纯粹：只负责把外部内容插入对话，支持 ↑↓ / ⌃P ⌃N / ↩ / Esc）
private struct AddContextMenuPopover: View {
    let selectedIndex: Int
    let onHover: (Int) -> Void
    let onSelect: (AddMenuItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(AddMenuItem.allCases.enumerated()), id: \.element.id) { index, item in
                AddContextMenuRow(
                    symbol: item.symbol,
                    color: item.color,
                    title: item.title,
                    isSelected: index == selectedIndex,
                    action: { onSelect(item) }
                )
                .onHover { if $0 { onHover(index) } }
            }
        }
        .padding(ComposerPopoverStyle.containerPadding)
        .frame(width: 204)
        .glassEffect(.regular, in: .rect(cornerRadius: ComposerPopoverStyle.cornerRadius))
    }
}

private struct AddContextMenuRow: View {
    let symbol: String
    let color: Color
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: ComposerPopoverStyle.iconTextSpacing) {
                ComposerPopoverBadge(symbol: symbol, color: color)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, ComposerPopoverStyle.rowHorizontalPadding)
            .padding(.vertical, ComposerPopoverStyle.rowVerticalPadding)
            .background(
                isSelected ? Color.primary.opacity(0.09) : Color.clear,
                in: RoundedRectangle(cornerRadius: ComposerPopoverStyle.rowCornerRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: ComposerPopoverStyle.rowCornerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

/// `@` 能力、技能与 Bot 菜单：与 `+` 菜单完全统一的 Liquid Glass 浮层设计，宽松双行排版 + 圆形彩色徽标 / Bot 头像
private struct MentionMenuView: View {
    let items: [MentionItem]
    let bots: [Bot]
    let selectedIndex: Int
    let onHover: (Int) -> Void
    let onSelect: (MentionItem) -> Void

    @State private var measuredContentHeight: CGFloat = 0

    private static let maxHeight: CGFloat = 360
    private static let maxWidth: CGFloat = 316

    private var resolvedScrollHeight: CGFloat {
        if measuredContentHeight > 0 {
            return min(measuredContentHeight, Self.maxHeight)
        }
        // 首帧兜底高度估算，避免浮层展开时高度跳变
        let sections = Set(items.map(\.category)).count
        let estimate = CGFloat(items.count) * 46 + CGFloat(sections) * 26 + 20
        return min(max(estimate, 60), Self.maxHeight)
    }

    var body: some View {
        Group {
            if items.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Text("没有匹配的能力")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                if index == 0 || items[index - 1].category != item.category {
                                    if index > 0 {
                                        Divider()
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 4)
                                    }
                                    Text(item.category.title)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 10)
                                        .padding(.top, index == 0 ? 4 : 2)
                                        .padding(.bottom, 4)
                                }
                                row(item, selected: index == selectedIndex)
                                    .id(index)
                                    .onHover { if $0 { onHover(index) } }
                                    .onTapGesture { onSelect(item) }
                            }
                        }
                        .padding(ComposerPopoverStyle.containerPadding)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredContentHeight = $0 }
                    }
                    .frame(height: resolvedScrollHeight)
                    .onChange(of: selectedIndex) { _, index in proxy.scrollTo(index) }
                }
            }
        }
        .frame(maxWidth: Self.maxWidth)
        .glassEffect(.regular, in: .rect(cornerRadius: ComposerPopoverStyle.cornerRadius))
    }

    private func row(_ item: MentionItem, selected: Bool) -> some View {
        HStack(spacing: ComposerPopoverStyle.iconTextSpacing) {
            badge(for: item)
                .opacity(item.isAvailable ? 1 : 0.5)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.isAvailable ? .primary : .secondary)
                    .lineLimit(1)
                Text(item.isAvailable ? item.subtitle : (item.unavailableReason ?? item.subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if !item.isAvailable {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, ComposerPopoverStyle.rowHorizontalPadding)
        .padding(.vertical, ComposerPopoverStyle.rowVerticalPadding)
        .background(
            selected ? Color.primary.opacity(0.09) : Color.clear,
            in: RoundedRectangle(cornerRadius: ComposerPopoverStyle.rowCornerRadius, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: ComposerPopoverStyle.rowCornerRadius, style: .continuous))
    }

    @ViewBuilder
    private func badge(for item: MentionItem) -> some View {
        if item.category == .bot, let matched = bots.first(where: { "bot:\($0.id)" == item.id || $0.name == item.title }) {
            BotAvatar(bot: matched, size: ComposerPopoverStyle.iconSize)
        } else {
            ComposerPopoverBadge(symbol: item.symbol, color: badgeColor(for: item))
        }
    }

    private func badgeColor(for item: MentionItem) -> Color {
        switch item.referenceName.lowercased() {
        case "reminders": return .blue
        case "calendar": return .red
        case "notes": return .orange
        case "shortcuts": return .indigo
        case "memory": return .purple
        default:
            switch item.category {
            case .tool: return .teal
            case .skill: return .cyan
            case .bot: return .blue
            }
        }
    }
}
