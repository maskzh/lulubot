import AppKit
import AgentBotCore
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动 Bot 头像列表与「+」新建按钮，底部常驻「快捷键 / 应用设置」
struct BotRail: View {
    @Bindable var state: AppState
    let isNewBotMenuPresented: Bool
    let onToggleNewBotMenu: () -> Void
    let onNewBotButtonHover: (Bool) -> Void
    let onNewBotButtonFrameChange: (CGRect) -> Void
    let onOpenBotWindow: (Bot) -> Void
    let onRequestDelete: (Bot) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static var avatarSize: CGFloat { WindowLayout.railAvatarSize }
    /// 置顶区与其余 Bot 之间分隔线的宽度
    private static let pinnedDividerWidth: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 正在拖动排序的 Bot
    @State private var draggingBotId: String?

    private var pinnedBots: [Bot] { state.bots.filter(\.isPinned) }
    private var otherBots: [Bot] { state.bots.filter { !$0.isPinned } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(pinnedBots) { railItem($0) }
                    if !pinnedBots.isEmpty, !otherBots.isEmpty {
                        Divider()
                            .frame(width: Self.pinnedDividerWidth)
                    }
                    ForEach(otherBots) { railItem($0) }

                    GlassEffectContainer {
                        Button(action: onToggleNewBotMenu) {
                            Image(systemName: "plus")
                                .font(.title3.weight(.medium))
                                .foregroundStyle(.primary)
                                .rotationEffect(.degrees(isNewBotMenuPresented ? 45 : 0))
                                .scaleEffect(isNewBotMenuPresented ? 0.92 : 1.0)
                                .animation(DS.Motion.resolve(DS.Motion.morph, reduceMotion: reduceMotion), value: isNewBotMenuPresented)
                                .frame(width: Self.avatarSize, height: Self.avatarSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .onHover(perform: onNewBotButtonHover)
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .named(QuickEntryView.rootCoordinateSpace))
                        } action: {
                            onNewBotButtonFrameChange($0)
                        }
                        .accessibilityLabel(isNewBotMenuPresented ? L("关闭新建 Bot 菜单", "Close New Bot Menu") : L("新建 Bot", "New Bot"))
                        .help(isNewBotMenuPresented ? L("关闭菜单 (Esc)", "Close Menu (Esc)") : L("新建 Bot", "New Bot"))
                    }
                    .padding(.top, DS.Spacing.xxs)
                }
                .padding(.vertical, DS.Spacing.md)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .scrollEdgeEffectStyle(.soft, for: .all)

            // 侧边栏底部固定辅助入口：快捷键 + 应用设置
            VStack(spacing: DS.Spacing.xs) {
                RailUtilityButton(
                    symbol: "keyboard",
                    accessibilityLabel: L("快捷键", "Shortcuts"),
                    help: L("快捷键 (⌘/)", "Shortcuts (⌘/)"),
                    action: onShowShortcuts
                )

                RailUtilityButton(
                    symbol: "gearshape",
                    accessibilityLabel: L("应用设置", "Settings"),
                    help: L("应用设置 (⌘,)", "Settings (⌘,)"),
                    action: onOpenSettings
                )
            }
            .padding(.top, DS.Spacing.sm)
            .padding(.bottom, WindowLayout.edgeVerticalInset)
            .frame(maxWidth: .infinity)
        }
    }

    private func railItem(_ bot: Bot) -> some View {
        Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenBotWindow(bot)
            } else {
                state.selectBot(bot)
            }
        } label: {
            SidebarBotItem(
                bot: bot,
                state: state.status(of: bot).state,
                isSelected: bot.id == state.selectedBot?.id
            )
        }
        .buttonStyle(.plain)
        .help(shortcutHelp(for: bot))
        .onDrag {
            draggingBotId = bot.id
            return NSItemProvider(object: bot.id as NSString)
        }
        .onDrop(of: [.text], delegate: BotRailDropDelegate(target: bot, state: state, draggingBotId: $draggingBotId))
        .contextMenu {
            Button(L("在新窗口中打开", "Open in New Window"), systemImage: "macwindow.badge.plus") { onOpenBotWindow(bot) }
            Button(L("在终端中打开会话", "Open Session in Terminal"), systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
            Button(L("在访达中显示目录", "Reveal in Finder"), systemImage: "folder") { revealWorkspace(bot) }
            Button(L("开启新话题", "New Topic"), systemImage: "plus.bubble") { state.resetBotContext(bot) }
            Button(
                bot.isPinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                systemImage: bot.isPinned ? "pin.slash" : "pin"
            ) {
                withAnimation(DS.Motion.quick) { state.togglePin(bot) }
            }
            if !bot.isLead {
                Button(L("设为 Lead", "Set as Lead"), systemImage: "star") { state.makeLead(bot) }
                Divider()
                Button(L("删除 Bot", "Delete Bot"), systemImage: "trash", role: .destructive) { onRequestDelete(bot) }
            }
        }
    }

    private func shortcutHelp(for bot: Bot) -> String {
        if let index = state.bots.firstIndex(where: { $0.id == bot.id }), index < 9 {
            return "\(bot.name)（⌘\(index + 1)）"
        }
        return bot.name
    }
}

/// 拖动排序：拖过其他 Bot 时实时换位，拖进另一分区即随之置顶或取消置顶
private struct BotRailDropDelegate: DropDelegate {
    let target: Bot
    let state: AppState
    @Binding var draggingBotId: String?

    func dropEntered(info: DropInfo) {
        guard let id = draggingBotId, id != target.id,
              let from = state.bots.firstIndex(where: { $0.id == id }),
              let to = state.bots.firstIndex(where: { $0.id == target.id }) else { return }
        var bots = state.bots
        var moved = bots.remove(at: from)
        moved.isPinned = target.isPinned
        bots.insert(moved, at: to)
        withAnimation(DS.Motion.quick) { state.arrangeBots(bots) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingBotId = nil
        return true
    }
}

/// 侧边栏底部辅助图标按钮（快捷键、应用设置）：统一 32×32 圆形悬停反馈，视觉克制不抢主操作
private struct RailUtilityButton: View {
    let symbol: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 32, height: 32)
                .background {
                    if isHovering {
                        Circle().fill(DS.Surface.tabPillFill)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .accessibilityLabel(accessibilityLabel)
        .help(help)
    }
}

/// 头像栏中的一项：头像 + 状态圆点（层级高于选中描边），选中时外圈强调色描边
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let isSelected: Bool

    private static let ringWidth: CGFloat = DS.Stroke.selectionRing
    private static let ringGap: CGFloat = DS.Spacing.xxs
    static let ringInset: CGFloat = ringWidth + ringGap

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        BotAvatar(bot: bot, size: size)
            .leadAntlers(bot.isLead, size: size)
            .padding(Self.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(BrandTheme.accent, lineWidth: Self.ringWidth)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size)
            }
            .contentShape(Circle())
            // 鹿角伸出头顶，为它预留空间，避免与上一项重叠或被滚动区裁掉
            .padding(.top, bot.isLead ? LeadAntlers.rise(for: size) - Self.ringInset : 0)
    }
}

/// 新建 Bot 浮动菜单（与 `+`、`@`、`⌘K` 共用同一套无三角 Liquid Glass 菜单规范，支持 ↑↓ / ⌃P ⌃N / ↩ / Esc）
struct NewBotAgentPopover: View {
    let agents: [ExternalAgent]
    let selectedIndex: Int
    let onHoverIndex: (Int) -> Void
    let onSelect: (ExternalAgent) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            Text(L("新建 Bot", "New Bot"))
                .font(DS.Typography.sectionHeader)
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.top, DS.Spacing.xs)
                .padding(.bottom, DS.Spacing.xs)

            if agents.isEmpty {
                Text(L("未检测到可用 Agent", "No installed Agents found"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.md)
            } else {
                ForEach(Array(agents.enumerated()), id: \.element.id) { index, agent in
                    Button {
                        onSelect(agent)
                    } label: {
                        HStack(spacing: DS.Spacing.md) {
                            AgentBrandIcon(agent: agent, size: 22)
                            Text(agent.name)
                                .font(.body)
                                .foregroundStyle(.primary)
                            Spacer(minLength: DS.Spacing.md)
                        }
                        .popoverRowSurface(isSelected: index == selectedIndex)
                    }
                    .buttonStyle(.plain)
                    .onHover { if $0 { onHoverIndex(index) } }
                }
            }
        }
        .padding(DS.Popover.containerPadding)
        .frame(width: 192)
    }
}

// MARK: - 顶部当前 Bot 信息胶囊

/// 工具栏居中的当前 Bot 胶囊内容：头像（Lead 带鹿角，右下角状态徽标）+ 名称 + 活跃子 Agent 计数
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?
    var activeSubagentCount: Int = 0

    private static let avatarSize: CGFloat = 24

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .leadAntlers(bot.isLead, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize)
                }
                // 头像连同鹿角整体在胶囊内居中：胶囊按下时玻璃会裁掉超出范围的内容
                .padding(.top, bot.isLead ? LeadAntlers.rise(for: Self.avatarSize) : 0)
            Text(bot.name)
                .font(.callout.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
            if activeSubagentCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "cpu")
                        .font(.caption2.weight(.semibold))
                    Text("\(activeSubagentCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(BrandTheme.accent)
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 2)
                .background(BrandTheme.subtleTintFill, in: Capsule())
            }
        }
        .padding(.trailing, DS.Spacing.xs)
        .help(helpText)
    }

    private var helpText: String {
        var parts = [agentName, statusText].compactMap { $0 }
        if activeSubagentCount > 0 {
            parts.append(L("\(activeSubagentCount) 个子 Agent 运行中", "\(activeSubagentCount) active subagents"))
        }
        return parts.joined(separator: " · ")
    }

    private var statusText: String {
        switch status.state {
        case .working: return status.message ?? L("正在处理", "Working")
        case .blocked: return L("等待你处理", "Needs Input")
        case .running: return L("运行中", "Running")
        case .idle: return L("空闲", "Idle")
        case .offline: return L("未启动", "Offline")
        }
    }
}
