import LuluBotCore
import SwiftUI

// MARK: - 统一「更多」下拉菜单（主窗口与独立窗口共用，⌘K）

/// 顶部右侧下拉菜单：专注当前 Bot 的会话操作（新窗口/主窗口、终端、Rex、重置上下文、设为 Lead、删除），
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
        case openInRex(Bot)
        case resetContext(Bot)
        case makeLead(Bot)
        case deleteBot(Bot)

        var id: String {
            switch self {
            case .openStandalone(let bot): return "action-standalone-\(bot.id)"
            case .focusInMain(let bot): return "action-main-\(bot.id)"
            case .openTerminal(let bot): return "action-terminal-\(bot.id)"
            case .openInRex(let bot): return "action-rex-\(bot.id)"
            case .resetContext(let bot): return "action-reset-\(bot.id)"
            case .makeLead(let bot): return "action-lead-\(bot.id)"
            case .deleteBot(let bot): return "action-delete-\(bot.id)"
            }
        }
    }

    private var allEntries: [Entry] {
        var items: [Entry] = [
            isStandalone ? .focusInMain(targetBot) : .openStandalone(targetBot),
            .openTerminal(targetBot)
        ]
        if state.isRexInstalled {
            items.append(.openInRex(targetBot))
        }
        items.append(.resetContext(targetBot))
        if !targetBot.isLead {
            items.append(.makeLead(targetBot))
            items.append(.deleteBot(targetBot))
        }
        return items
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            // 独立窗口：第一行是窗口材质切换（选择后菜单保持打开，便于对比效果）
            if isStandalone {
                WindowMaterialPicker(selection: Binding(
                    get: { state.windowMaterial(for: targetBot.id) },
                    set: { state.setWindowMaterial($0, for: targetBot.id) }
                ))
                .fixedSize()
                .frame(maxWidth: .infinity)
                .padding(.vertical, DS.Spacing.xs)
                Divider()
                    .padding(.vertical, DS.Spacing.xs)
                    .padding(.horizontal, DS.Spacing.sm)
            }
            ForEach(Array(allEntries.enumerated()), id: \.element.id) { index, entry in
                if case .deleteBot = entry {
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

        case .openInRex:
            actionRow(symbol: "apple.terminal.on.rectangle", title: L("在 Rex 中打开会话", "Open in Rex"), shortcut: "⌥⌘R", primary: primaryStyle, secondary: secondaryStyle)

        case .resetContext:
            actionRow(symbol: "plus.bubble", title: L("开启新话题", "New Topic"), shortcut: "⌥⌘N", primary: primaryStyle, secondary: secondaryStyle)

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
        case .openInRex(let bot):
            onClose()
            state.openInRex(for: bot)
        case .resetContext(let bot):
            onClose()
            state.resetBotContext(bot)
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
            return false
        }
    }
}

// MARK: - 快捷键一览纯展示弹窗（侧栏快捷键图标 / ⌘/）

struct ShortcutsReferenceSheet: View {
    let quickEntryDisplay: String
    /// 是否安装 Rex（决定是否展示「在 Rex 中打开会话」入口）
    let rexInstalled: Bool
    let onClose: () -> Void

    private var sections: [ShortcutReferenceSection] {
        KeyboardShortcutMatcher.referenceSections(quickEntryDisplay: quickEntryDisplay, rexInstalled: rexInstalled)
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
