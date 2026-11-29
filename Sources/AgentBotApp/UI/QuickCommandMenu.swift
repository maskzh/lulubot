import AgentBotCore
import SwiftUI

// MARK: - 统一「更多」下拉菜单（主窗口与独立窗口共用，⌘K）

/// 顶部右侧下拉菜单：专注当前 Bot 的会话操作（新窗口/主窗口、终端、访达、重置上下文、设为 Lead、删除），
/// 通过统一的 `PopoverEventMonitor` 同时处理外部点击收起与 ↑↓ / ⌃P ⌃N / ↩ / Esc 键盘导航
struct QuickCommandMenuPopover: View {
    @Bindable var state: AppState
    let targetBot: Bot
    let isStandalone: Bool
    let isHoveringAnchorArea: () -> Bool
    let onClose: () -> Void
    let onOpenBotWindow: (Bot) -> Void
    let onFocusInMainWindow: (Bot) -> Void
    let onRequestDelete: (Bot) -> Void

    @State private var highlightedIndex: Int = 0
    @State private var eventMonitor = PopoverEventMonitor()

    private enum Entry: Identifiable {
        case openStandalone(Bot)
        case focusInMain(Bot)
        case openTerminal(Bot)
        case revealWorkspace(Bot)
        case resetContext(Bot)
        case windowMaterial(Bot)
        case makeLead(Bot)
        case deleteBot(Bot)

        var id: String {
            switch self {
            case .openStandalone(let bot): return "action-standalone-\(bot.id)"
            case .focusInMain(let bot): return "action-main-\(bot.id)"
            case .openTerminal(let bot): return "action-terminal-\(bot.id)"
            case .revealWorkspace(let bot): return "action-finder-\(bot.id)"
            case .resetContext(let bot): return "action-reset-\(bot.id)"
            case .windowMaterial(let bot): return "action-material-\(bot.id)"
            case .makeLead(let bot): return "action-lead-\(bot.id)"
            case .deleteBot(let bot): return "action-delete-\(bot.id)"
            }
        }

        /// 是否在前面加分隔线（窗口设置、删除各自成组）
        var startsGroup: Bool {
            switch self {
            case .windowMaterial, .deleteBot: true
            default: false
            }
        }
    }

    private var allEntries: [Entry] {
        var items: [Entry] = [
            isStandalone ? .focusInMain(targetBot) : .openStandalone(targetBot),
            .openTerminal(targetBot),
            .revealWorkspace(targetBot),
            .resetContext(targetBot)
        ]
        if isStandalone {
            items.append(.windowMaterial(targetBot))
        }
        if !targetBot.isLead {
            items.append(.makeLead(targetBot))
            items.append(.deleteBot(targetBot))
        }
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            ForEach(Array(allEntries.enumerated()), id: \.element.id) { index, entry in
                if entry.startsGroup {
                    Divider()
                        .padding(.vertical, DS.Spacing.xs)
                        .padding(.horizontal, DS.Spacing.sm)
                }
                rowView(for: entry, index: index)
            }
        }
        .padding(DS.Popover.containerPadding)
        .frame(width: 252)
        .onAppear {
            highlightedIndex = 0
            eventMonitor.start(
                isHoveringPopover: { isHoveringAnchorArea() },
                onNavigate: handleNavigation,
                onDismiss: { onClose() }
            )
        }
        .onDisappear { eventMonitor.stop() }
    }

    @ViewBuilder
    private func rowView(for entry: Entry, index: Int) -> some View {
        let isHighlighted = index == clampedIndex
        let isDestructive: Bool = {
            if case .deleteBot = entry { return true }
            return false
        }()
        Button {
            perform(entry)
        } label: {
            rowContent(for: entry)
                .popoverRowSurface(isSelected: isHighlighted, isDestructive: isDestructive)
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering { highlightedIndex = index }
        }
    }

    @ViewBuilder
    private func rowContent(for entry: Entry) -> some View {
        let primaryStyle = AnyShapeStyle(.primary)
        let secondaryStyle = AnyShapeStyle(.secondary)

        switch entry {
        case .openStandalone:
            actionRow(symbol: "macwindow.badge.plus", title: L("在新窗口中打开", "Open in New Window"), shortcut: "⌥⌘O", primary: primaryStyle, secondary: secondaryStyle)

        case .focusInMain:
            actionRow(symbol: "macwindow", title: L("在主窗口中打开", "Open in Main Window"), shortcut: "⌥⌘O", primary: primaryStyle, secondary: secondaryStyle)

        case .openTerminal:
            actionRow(symbol: "terminal", title: L("在终端中打开会话", "Open in Terminal"), shortcut: "⌥⌘T", primary: primaryStyle, secondary: secondaryStyle)

        case .revealWorkspace:
            actionRow(symbol: "folder", title: L("在访达中显示目录", "Reveal in Finder"), shortcut: "⌥⌘R", primary: primaryStyle, secondary: secondaryStyle)

        case .resetContext:
            actionRow(symbol: "plus.bubble", title: L("开启新话题", "New Topic"), shortcut: "⌥⌘N", primary: primaryStyle, secondary: secondaryStyle)

        case .windowMaterial(let bot):
            HStack(spacing: DS.Spacing.md) {
                Image(systemName: "square.2.layers.3d")
                    .frame(width: 20)
                    .foregroundStyle(secondaryStyle)
                Text(L("窗口材质", "Material"))
                    .font(.body)
                    .lineLimit(1)
                Spacer(minLength: DS.Spacing.sm)
                Picker(L("窗口材质", "Material"), selection: Binding(
                    get: { state.windowMaterial(for: bot.id) },
                    set: { state.setWindowMaterial($0, for: bot.id) }
                )) {
                    ForEach(WindowMaterial.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .fixedSize()
            }

        case .makeLead:
            actionRow(symbol: "star", title: L("设为 Lead", "Set as Lead"), shortcut: nil, primary: primaryStyle, secondary: secondaryStyle)

        case .deleteBot:
            let dangerStyle = AnyShapeStyle(.red)
            actionRow(symbol: "trash", title: L("删除 Bot", "Delete Bot"), shortcut: nil, primary: dangerStyle, secondary: dangerStyle)
        }
    }

    private func actionRow(
        symbol: String,
        title: String,
        shortcut: String?,
        primary: AnyShapeStyle,
        secondary: AnyShapeStyle
    ) -> some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: symbol)
                .frame(width: 20)
                .foregroundStyle(secondary)
            Text(title)
                .font(.body)
                .foregroundStyle(primary)
                .lineLimit(1)
            Spacer(minLength: DS.Spacing.sm)
            if let shortcut {
                Text(shortcut)
                    .font(DS.Typography.shortcut)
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
        case .resetContext(let bot):
            onClose()
            state.resetBotContext(bot)
        case .windowMaterial(let bot):
            // 回车依次切换，菜单保持打开便于对比效果
            stepWindowMaterial(of: bot, by: 1)
        case .makeLead(let bot):
            onClose()
            state.makeLead(bot)
        case .deleteBot(let bot):
            onRequestDelete(bot)
        }
    }

    private func handleNavigation(_ nav: ListNavigationAction) -> Bool {
        let entries = allEntries
        let count = entries.count
        switch nav {
        case .moveUp:
            if count > 0 { highlightedIndex = (clampedIndex - 1 + count) % count }
            return true
        case .moveDown:
            if count > 0 { highlightedIndex = (clampedIndex + 1) % count }
            return true
        case .confirm:
            if entries.indices.contains(clampedIndex) { perform(entries[clampedIndex]) }
            return true
        case .cancel:
            onClose()
            return true
        case .expand, .collapse:
            // 高亮在窗口材质行时，左右方向键切换材质
            guard entries.indices.contains(clampedIndex), case .windowMaterial(let bot) = entries[clampedIndex] else { return false }
            stepWindowMaterial(of: bot, by: nav == .expand ? 1 : -1)
            return true
        }
    }

    private func stepWindowMaterial(of bot: Bot, by step: Int) {
        let all = WindowMaterial.allCases
        guard let index = all.firstIndex(of: state.windowMaterial(for: bot.id)) else { return }
        state.setWindowMaterial(all[(index + step + all.count) % all.count], for: bot.id)
    }
}

// MARK: - 快捷键一览纯展示弹窗（侧栏快捷键图标 / ⌘/）

struct ShortcutsReferenceSheet: View {
    let quickEntryDisplay: String
    let onClose: () -> Void

    private var sections: [ShortcutReferenceSection] {
        KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: quickEntryDisplay)
    }

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: L("快捷键", "Keyboard Shortcuts"), onClose: onClose)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { section in
                        VStack(alignment: .leading, spacing: DS.Spacing.md) {
                            Text(section.title)
                                .font(DS.Typography.sectionHeader)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, DS.Spacing.xs)

                            VStack(spacing: 0) {
                                ForEach(Array(section.items.enumerated()), id: \.element.id) { index, item in
                                    HStack(spacing: DS.Spacing.xl) {
                                        Text(item.title)
                                            .font(.callout)
                                            .foregroundStyle(.primary)
                                        Spacer(minLength: DS.Spacing.xl)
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
                                    .padding(.horizontal, DS.Spacing.xl)
                                    .padding(.vertical, DS.Spacing.md)

                                    if index < section.items.count - 1 {
                                        Divider()
                                            .padding(.leading, DS.Spacing.xl)
                                    }
                                }
                            }
                            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        }
                    }
                }
                .padding(DS.Spacing.section)
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .frame(width: 440, height: 500)
        .background(.windowBackground)
    }
}
