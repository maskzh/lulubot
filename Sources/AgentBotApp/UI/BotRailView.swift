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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(state.bots) { bot in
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
                        .contextMenu {
                            Button("在新窗口中打开", systemImage: "macwindow.badge.plus") { onOpenBotWindow(bot) }
                            Button("在终端中打开会话", systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                            Button("在访达中显示目录", systemImage: "folder") { revealWorkspace(bot) }
                            Button("重置上下文", systemImage: "arrow.counterclockwise") { state.resetBotContext(bot) }
                            if !bot.isLead {
                                Button("设为 Lead", systemImage: "star") { state.makeLead(bot) }
                                Divider()
                                Button("删除 Bot", systemImage: "trash", role: .destructive) { onRequestDelete(bot) }
                            }
                        }
                    }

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
                        .accessibilityLabel(isNewBotMenuPresented ? "关闭新建 Bot 菜单" : "新建 Bot")
                        .help(isNewBotMenuPresented ? "关闭菜单 (Esc)" : "新建 Bot")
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
                    accessibilityLabel: "快捷键",
                    help: "快捷键 (⌘/)",
                    action: onShowShortcuts
                )

                RailUtilityButton(
                    symbol: "gearshape",
                    accessibilityLabel: "应用设置",
                    help: "应用设置 (⌘,)",
                    action: onOpenSettings
                )
            }
            .padding(.top, DS.Spacing.sm)
            .padding(.bottom, WindowLayout.edgeVerticalInset)
            .frame(maxWidth: .infinity)
        }
    }

    private func shortcutHelp(for bot: Bot) -> String {
        if let index = state.bots.firstIndex(where: { $0.id == bot.id }), index < 9 {
            return "\(bot.name)（⌘\(index + 1)）"
        }
        return bot.name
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
            .padding(Self.ringInset)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(BrandTheme.accent, lineWidth: Self.ringWidth)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size, isLead: bot.isLead)
                    .offset(x: -1, y: -1)
            }
            .contentShape(Circle())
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
            Text("新建 Bot")
                .font(DS.Typography.sectionHeader)
                .foregroundStyle(.secondary)
                .padding(.horizontal, DS.Spacing.lg)
                .padding(.top, DS.Spacing.xs)
                .padding(.bottom, DS.Spacing.xs)

            if agents.isEmpty {
                Text("未检测到可用 Agent")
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

/// 工具栏居中的当前 Bot 胶囊内容：头像（右下角状态/Lead 徽标）+ 名称 + 活跃子 Agent 计数
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?
    var activeSubagentCount: Int = 0

    private static let avatarSize: CGFloat = 24

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            BotAvatar(bot: bot, size: Self.avatarSize)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize, isLead: bot.isLead)
                }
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
            parts.append("\(activeSubagentCount) 个子 Agent 运行中")
        }
        return parts.joined(separator: " · ")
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
