import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 底部输入区：全部 `@` 上下文、附件、工具、技能与 Bot 均以原子化微胶囊直接内联在输入框中，零割裂
struct ChatComposerView: View {
    @Bindable var state: AppState
    /// 对话对象（单聊 Bot 或群聊），草稿、上下文与焦点都按它的会话 id 存
    let target: ChatTarget?
    let addMenuToggleTrigger: Int
    let onRegionScreenshot: () -> Void

    /// 宽屏下的输入框最大宽度（取统一内容宽度）
    static var maxComposerWidth: CGFloat { WindowLayout.maxContentWidth }
    /// 输入框单行高度（与顶部胶囊按钮等高）
    static var fieldHeight: CGFloat { WindowLayout.controlHeight }
    /// 输入框圆角（单行时为胶囊）
    private static var fieldRadius: CGFloat { fieldHeight / 2 }
    /// 文本区单行最小高度（与外层 36pt 胶囊动态配平上下内边距，确保中英文与发送按钮严格居中）
    private static let textMinHeight: CGFloat = 18

    @State private var textHeight: CGFloat = textMinHeight
    @State private var isAddMenuPresented = false
    @State private var addMenuSelectedIndex = 0
    @State private var isHoveringAddArea = false
    @State private var addMenuMonitor = PopoverEventMonitor()
    @State private var mentionSelectedIndex = 0
    /// 键盘移动 @ 菜单选中项的次数：只有键盘移动才滚动到选中项，悬停不滚动（避免边缘行来回抖）
    @State private var mentionKeyboardRevision = 0
    @State private var suppressedMentionKey: String?
    /// 输入框是否持有焦点：失焦时 `@` 菜单收起
    @State private var isTextFocused = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 所在窗口是否为当前活跃窗口：同一 Bot 的草稿在主窗口与独立窗口间共享，@ 菜单只在活跃窗口弹出
    @Environment(\.controlActiveState) private var controlActiveState

    private var bot: Bot? { target?.bot }

    private var currentDraft: ComposerDraft {
        state.draft(for: target?.id)
    }

    private var draftPlainKey: String {
        currentDraft.segments.plainText
    }

    private var activeMentionMatch: (range: Range<String.Index>, query: String)? {
        guard controlActiveState == .key, isTextFocused, suppressedMentionKey != draftPlainKey else { return nil }
        return currentDraft.activeMentionQuery
    }

    private var filteredMentions: [MentionItem] {
        guard let match = activeMentionMatch else { return [] }
        return MentionParser.filter(state.buildMentionCatalog(for: target), query: match.query)
    }

    private var pendingTask: DispatchTask? {
        guard let target else { return nil }
        return state.tasks(for: target.id).last(where: { $0.status.isPending })
    }

    private var canSubmit: Bool {
        guard target != nil, !state.isDispatching else { return false }
        return currentDraft.segments.hasContent || state.contextEnvelope(for: target?.id).hasPayload
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                addButton
                field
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
                        Text(state.isCapturingScreenshot ? L("正在框选截图…", "Capturing screenshot…") : L("正在读取选中内容…", "Reading selection…"))
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .frame(height: 26)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, Self.fieldHeight + 10)
                    .transition(.opacity)
                }
            }
            .animation(DS.Motion.resolve(DS.Motion.standard, reduceMotion: reduceMotion), value: state.statusBanner)
            .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: state.isCapturingContext || state.isCapturingScreenshot)
            .overlay(alignment: .bottomLeading) {
                if isAddMenuPresented {
                    AddContextMenuPopover(
                        selectedIndex: addMenuSelectedIndex,
                        onHover: { addMenuSelectedIndex = $0 },
                        onSelect: performAddMenuItem
                    )
                    .padding(.bottom, Self.fieldHeight + WindowLayout.popoverSpacing)
                    .onHover { isHoveringAddArea = $0 }
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.92, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if activeMentionMatch != nil {
                    MentionMenuView(
                        items: filteredMentions,
                        bots: state.bots,
                        selectedIndex: selectedMentionIndex,
                        scrollRevision: mentionKeyboardRevision,
                        onHover: { mentionSelectedIndex = $0 },
                        onSelect: applyMention
                    )
                    .padding(.leading, Self.fieldHeight + WindowLayout.popoverSpacing)
                    .padding(.bottom, Self.fieldHeight + WindowLayout.popoverSpacing)
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94, anchor: .bottomLeading).combined(with: .opacity))
                }
            }
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: isAddMenuPresented)
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: activeMentionMatch != nil)
        }
        .frame(maxWidth: Self.maxComposerWidth)
        .padding(.horizontal, WindowLayout.edgeHorizontalInset)
        .padding(.top, DS.Spacing.sm)
        .padding(.bottom, WindowLayout.edgeVerticalInset)
        .frame(maxWidth: .infinity)
        .onChange(of: draftPlainKey) { _, newValue in
            if suppressedMentionKey != newValue { suppressedMentionKey = nil }
            mentionSelectedIndex = 0
            if activeMentionMatch != nil, isAddMenuPresented {
                closeAddMenu()
            }
        }
        .onChange(of: activeMentionMatch != nil) { _, isOpen in
            if isOpen, let bot { state.refreshSkills(for: bot) }
        }
        .onChange(of: addMenuToggleTrigger) { _, _ in
            toggleAddMenu()
        }
        .onChange(of: isAddMenuPresented) { _, open in
            if open {
                addMenuMonitor.start(
                    isHoveringPopover: { isHoveringAddArea },
                    onNavigate: handleAddMenuNavigation,
                    onDismiss: closeAddMenu
                )
            } else {
                addMenuMonitor.stop()
            }
        }
        .onDisappear { addMenuMonitor.stop() }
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
                .animation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion), value: isAddMenuPresented)
                .frame(width: Self.fieldHeight, height: Self.fieldHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .onHover { isHoveringAddArea = $0 }
        .accessibilityLabel(isAddMenuPresented ? L("关闭添加菜单", "Close Add Menu") : L("添加内容", "Add Content"))
        .help(isAddMenuPresented ? L("关闭菜单 (Esc)", "Close Menu (Esc)") : L("添加内容 (⌘U)", "Add Content (⌘U)"))
    }

    private func toggleAddMenu() {
        withAnimation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion)) {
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
        withAnimation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion)) {
            isAddMenuPresented = false
        }
    }

    private func performAddMenuItem(_ item: AddMenuItem) {
        closeAddMenu()
        switch item {
        case .screenshot:
            onRegionScreenshot()
        case .chooseFiles:
            state.chooseFilesToAttach(for: target?.id)
        case .clipboard:
            state.attachFromClipboard(for: target?.id, includePlainText: true)
        case .selection:
            state.captureSelectionManually(for: target?.id)
        }
    }

    private func handleAddMenuNavigation(_ nav: ListNavigationAction) -> Bool {
        let items = AddMenuItem.allCases
        let count = items.count
        switch nav {
        case .moveUp:
            addMenuSelectedIndex = (addMenuSelectedIndex - 1 + count) % count
            return true
        case .moveDown:
            addMenuSelectedIndex = (addMenuSelectedIndex + 1) % count
            return true
        case .confirm:
            if items.indices.contains(addMenuSelectedIndex) {
                performAddMenuItem(items[addMenuSelectedIndex])
            }
            return true
        case .cancel:
            closeAddMenu()
            return true
        case .expand, .collapse:
            return false
        }
    }

    /// 玻璃胶囊输入框 + 内部上下右边距一致（均为 5pt）的标准原生玻璃发送/停止按钮
    private var field: some View {
        let displayedTextHeight = max(textHeight, Self.textMinHeight)
        let verticalPadding = max(DS.Control.composerButtonInset, (Self.fieldHeight - displayedTextHeight) / 2)
        return HStack(alignment: .bottom, spacing: 6) {
            ChatComposerTextView(
                draft: currentDraft,
                measuredHeight: $textHeight,
                placeholder: target.map { L("发消息给 \($0.name)", "Message \($0.name)") } ?? L("请先新建 Bot", "Create a Bot first"),
                focusRevision: state.focusRevision(for: target?.id),
                isMentionMenuOpen: activeMentionMatch != nil,
                onSegmentsChanged: { segments in
                    state.syncDraftFromEditor(segments, for: target?.id)
                },
                onSubmit: submit,
                onMentionMoveUp: { shiftMention(-1) },
                onMentionMoveDown: { shiftMention(1) },
                onMentionConfirm: {
                    if let index = selectedMentionIndex { applyMention(filteredMentions[index]) }
                },
                onMentionDismiss: { suppressedMentionKey = draftPlainKey },
                onPasteMediaFromClipboard: { state.attachFromClipboard(for: target?.id, includePlainText: false) },
                onDropFileURLs: { urls in
                    state.addDroppedURLs(urls, for: target?.id)
                    state.bumpFocus(for: target?.id)
                },
                onFocusChanged: { isTextFocused = $0 }
            )
            .frame(height: displayedTextHeight)
            .padding(.vertical, verticalPadding)
            .padding(.leading, 14)

            // 按钮直径 26pt 放入 36pt 胶囊：上 5pt、下 5pt、右 5pt 完全一致且同心圆角对齐
            sendOrStopButton
                .frame(width: DS.Control.composerButtonSize, height: DS.Control.composerButtonSize)
                .frame(height: Self.fieldHeight)
                .padding(.trailing, DS.Control.composerButtonInset)
        }
        .frame(minHeight: Self.fieldHeight)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: Self.fieldRadius))
    }

    @ViewBuilder
    private var sendOrStopButton: some View {
        let size = DS.Control.composerButtonSize
        if !canSubmit, let pendingTask {
            Button {
                if let group = target?.group { state.stopConversation(group.id) } else { state.cancelTask(pendingTask) }
            } label: {
                Image(systemName: "stop.fill")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: size, height: size)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel(L("停止", "Stop"))
            .help(L("停止 (⌘.)", "Stop (⌘.)"))
        } else if canSubmit {
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(BrandTheme.accent, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("发送", "Send"))
            .help(L("发送 (↩)", "Send (↩)"))
        } else {
            Image(systemName: "arrow.up")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.primary.opacity(0.28))
                .frame(width: size, height: size)
                .background(.primary.opacity(0.08), in: Circle())
                .accessibilityLabel(L("发送", "Send"))
                .help(L("发送 (↩)", "Send (↩)"))
        }
    }

    // MARK: - `@` 菜单

    /// 当前选中项：不可用项不能选中，落在不可用项上时顺延到下一个可用项
    private var selectedMentionIndex: Int? {
        let clamped = min(max(mentionSelectedIndex, 0), max(filteredMentions.count - 1, 0))
        return filteredMentions.availableMentionIndex(from: clamped, step: 1)
    }

    private func shiftMention(_ delta: Int) {
        guard let current = selectedMentionIndex,
              let next = filteredMentions.availableMentionIndex(from: current + delta, step: delta) else { return }
        mentionSelectedIndex = next
        mentionKeyboardRevision += 1
    }

    private func applyMention(_ item: MentionItem) {
        mentionSelectedIndex = 0
        state.insertInlineToken(InlineToken.fromMention(item), replacingActiveQuery: true, for: target?.id)
        state.bumpFocus(for: target?.id)
    }

    private func submit() {
        guard canSubmit else { return }
        switch target {
        case .group(let group): state.dispatchGroupDraft(group)
        case .bot(let bot): state.dispatchDraft(for: bot)
        case nil: break
        }
    }
}

/// 统一的 28pt 圆形彩色图标徽标（`+` 与 `@` 浮层共用）
private struct ComposerPopoverBadge: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.callout.weight(.semibold))
            .foregroundStyle(.white)
            .frame(width: DS.Popover.iconSize, height: DS.Popover.iconSize)
            .background(color.gradient, in: Circle())
    }
}

/// `+` 菜单项枚举（菜单展示与键盘上下选择共用同一数据源）
private enum AddMenuItem: Int, CaseIterable, Identifiable {
    case chooseFiles
    case clipboard
    case selection
    case screenshot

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
        case .screenshot: return DS.SemanticColor.color(for: .screenshot)
        case .chooseFiles: return DS.SemanticColor.color(for: .file)
        case .clipboard: return .teal
        case .selection: return DS.SemanticColor.color(for: .selection)
        }
    }

    var title: String {
        switch self {
        case .screenshot: return L("框选截图", "Capture Screenshot")
        case .chooseFiles: return L("选择文件", "Choose Files")
        case .clipboard: return L("剪贴板", "Clipboard")
        case .selection: return L("选中的文字", "Selected Text")
        }
    }
}

/// 仿 Apple Messages 向上展开的「+」内容与附件菜单（职责纯粹：只负责把外部内容插入对话，支持 ↑↓ / ⌃P ⌃N / ↩ / Esc）
private struct AddContextMenuPopover: View {
    let selectedIndex: Int
    let onHover: (Int) -> Void
    let onSelect: (AddMenuItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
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
        .padding(DS.Popover.containerPadding)
        .frame(width: 204)
        .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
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
            HStack(spacing: DS.Popover.iconTextSpacing) {
                ComposerPopoverBadge(symbol: symbol, color: color)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .popoverRowSurface(isSelected: isSelected)
        }
        .buttonStyle(.plain)
    }
}

/// `@` 能力、技能与 Bot 菜单：与 `+` 菜单完全统一的 Liquid Glass 浮层设计，宽松双行排版 + 圆形彩色徽标 / Bot 头像
private struct MentionMenuView: View {
    let items: [MentionItem]
    let bots: [Bot]
    let selectedIndex: Int?
    /// 键盘移动选中项时递增，触发滚动到选中项
    let scrollRevision: Int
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
                HStack(spacing: DS.Spacing.md) {
                    Image(systemName: "magnifyingglass")
                        .font(.callout)
                        .foregroundStyle(.tertiary)
                    Text(L("没有匹配的能力", "No matching capabilities"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .frame(height: 52)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                if index == 0 || items[index - 1].category != item.category {
                                    if index > 0 {
                                        Divider()
                                            .padding(.horizontal, DS.Spacing.lg)
                                            .padding(.vertical, DS.Spacing.xs)
                                    }
                                    Text(item.category.title)
                                        .font(DS.Typography.sectionHeader)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, DS.Spacing.lg)
                                        .padding(.top, index == 0 ? DS.Spacing.xs : DS.Spacing.xxs)
                                        .padding(.bottom, DS.Spacing.xs)
                                }
                                Button { onSelect(item) } label: {
                                    row(item, selected: index == selectedIndex)
                                }
                                .buttonStyle(.plain)
                                // 不可用项不能点选、不随悬停高亮
                                .disabled(!item.isAvailable)
                                .id(index)
                                .onHover { if $0, item.isAvailable { onHover(index) } }
                            }
                        }
                        .padding(DS.Popover.containerPadding)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredContentHeight = $0 }
                    }
                    .frame(height: resolvedScrollHeight)
                    // 内容不超宽，禁止横向弹性回弹（触控板横扫时内容不左右晃）
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: scrollRevision) { _, _ in
                        if let selectedIndex { proxy.scrollTo(selectedIndex) }
                    }
                }
            }
        }
        .frame(maxWidth: Self.maxWidth)
        .glassEffect(.regular, in: .rect(cornerRadius: DS.Popover.cornerRadius))
    }

    private func row(_ item: MentionItem, selected: Bool) -> some View {
        HStack(spacing: DS.Popover.iconTextSpacing) {
            badge(for: item)
                .opacity(item.isAvailable ? 1 : 0.5)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(item.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.isAvailable ? .primary : .secondary)
                    .lineLimit(1)
                Text(item.isAvailable ? item.subtitle : (item.unavailableReason ?? item.subtitle))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Spacing.md)

            if !item.isAvailable {
                Image(systemName: "lock.fill")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }
        }
        .popoverRowSurface(isSelected: selected)
    }

    @ViewBuilder
    private func badge(for item: MentionItem) -> some View {
        if item.category == .bot, let matched = bots.first(where: { "bot:\($0.id)" == item.id || $0.name == item.title }) {
            BotAvatar(bot: matched, size: DS.Popover.iconSize)
        } else {
            ComposerPopoverBadge(symbol: item.symbol, color: DS.SemanticColor.color(for: item))
        }
    }
}
