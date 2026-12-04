import AppKit
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动会话列表（Bot 与群聊混排，可拖拽排序与置顶）与「+」新建按钮，底部常驻「快捷键 / 应用设置」
struct BotRail: View {
    @Bindable var state: AppState
    let isNewBotMenuPresented: Bool
    let onToggleNewBotMenu: () -> Void
    let onNewBotButtonHover: (Bool) -> Void
    let onNewBotButtonFrameChange: (CGRect) -> Void
    let onOpenWindow: (ChatTarget) -> Void
    let onRequestDelete: (Bot) -> Void
    let onRequestDeleteGroup: (BotGroup) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static var avatarSize: CGFloat { WindowLayout.railAvatarSize }
    /// 置顶区与其余 Bot 之间分隔线的宽度
    private static let pinnedDividerWidth: CGFloat = 28
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 正在拖动排序的会话
    @State private var draggingId: String?

    private var pinnedTargets: [ChatTarget] { state.railTargets.filter(state.isPinned) }
    private var otherTargets: [ChatTarget] { state.railTargets.filter { !state.isPinned($0) } }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(pinnedTargets) { railItem($0) }
                    if !pinnedTargets.isEmpty, !otherTargets.isEmpty {
                        Divider()
                            .frame(width: Self.pinnedDividerWidth)
                    }
                    ForEach(otherTargets) { railItem($0) }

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

    private func railItem(_ target: ChatTarget) -> some View {
        Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenWindow(target)
            } else {
                switch target {
                case .bot(let bot): state.selectBot(bot)
                case .group(let group): state.selectGroup(group)
                }
            }
        } label: {
            switch target {
            case .bot(let bot):
                SidebarBotItem(
                    bot: bot,
                    state: state.status(of: bot).state,
                    isSelected: bot.id == state.selectedTarget?.id
                )
            case .group(let group):
                SidebarGroupItem(
                    members: state.members(of: target),
                    isBusy: !state.busyMembers(of: group).isEmpty,
                    isSelected: group.id == state.selectedTarget?.id
                )
            }
        }
        .buttonStyle(.plain)
        .help(shortcutHelp(for: target))
        .onDrag {
            draggingId = target.id
            return NSItemProvider(object: target.id as NSString)
        }
        .onDrop(of: [.text], delegate: RailDropDelegate(target: target, state: state, draggingId: $draggingId))
        .contextMenu {
            Button(L("在新窗口中打开", "Open in New Window"), systemImage: "macwindow.badge.plus") { onOpenWindow(target) }
            if let bot = target.bot {
                Button(L("在终端中打开会话", "Open Session in Terminal"), systemImage: "terminal") { state.openAttachInTerminal(for: bot) }
                if state.isRexInstalled {
                    Button(L("在 Rex 中打开会话", "Open Session in Rex"), systemImage: "apple.terminal.on.rectangle") { state.openInRex(for: bot) }
                }
                Button(L("开启新话题", "New Topic"), systemImage: "plus.bubble") { state.resetBotContext(bot) }
            }
            Button(
                state.isPinned(target) ? L("取消置顶", "Unpin") : L("置顶", "Pin"),
                systemImage: state.isPinned(target) ? "pin.slash" : "pin"
            ) {
                withAnimation(DS.Motion.quick) { state.togglePin(target) }
            }
            switch target {
            case .bot(let bot):
                if !bot.isLead {
                    Button(L("设为 Lead", "Set as Lead"), systemImage: "star") { state.makeLead(bot) }
                    Divider()
                    Button(L("删除 Bot", "Delete Bot"), systemImage: "trash", role: .destructive) { onRequestDelete(bot) }
                }
            case .group(let group):
                Divider()
                Button(L("删除群聊", "Delete Group"), systemImage: "trash", role: .destructive) { onRequestDeleteGroup(group) }
            }
        }
    }

    private func shortcutHelp(for target: ChatTarget) -> String {
        if let index = state.railTargets.firstIndex(where: { $0.id == target.id }), index < 9 {
            return "\(target.name)（⌘\(index + 1)）"
        }
        return target.name
    }
}

/// 拖动排序：拖过其他会话时实时换位，拖进另一分区即随之置顶或取消置顶
private struct RailDropDelegate: DropDelegate {
    let target: ChatTarget
    let state: AppState
    @Binding var draggingId: String?

    func dropEntered(info: DropInfo) {
        var order = state.railTargets.map(\.id)
        guard let id = draggingId, id != target.id,
              let from = order.firstIndex(of: id),
              let to = order.firstIndex(of: target.id) else { return }
        var pinned = Set(state.railTargets.filter(state.isPinned).map(\.id))
        if state.isPinned(target) { pinned.insert(id) } else { pinned.remove(id) }
        order.insert(order.remove(at: from), at: to)
        withAnimation(DS.Motion.quick) { state.arrangeRail(order, pinned: pinned) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingId = nil
        return true
    }
}

/// 侧边栏底部辅助图标按钮（快捷键、应用设置）：统一 32×32 圆形悬停反馈，视觉克制不抢主操作
private struct RailUtilityButton: View {
    let symbol: String
    let accessibilityLabel: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .frame(width: 32, height: 32)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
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
            // 徽标绘制在选中环之上；挂在外框上后反向偏移留白，保持以头像圆周定位、位置不变
            .overlay(alignment: .bottomTrailing) {
                BotStatusBadge(state: state, avatarSize: size, isLead: bot.isLead)
                    .offset(x: -Self.ringInset, y: -Self.ringInset)
            }
            .contentShape(Circle())
            // 悬停时选中圈位置露出一圈浅底，放在鹿角留白之前保证与头像同心
            .hoverRow(in: Circle(), isSelected: isSelected)
            // 鹿鹿的鹿角伸出头顶，为它预留空间，避免与上一项重叠或被滚动区裁掉
            .padding(.top, bot.usesLuluAvatar ? LuluAvatar.rise(for: size) - Self.ringInset : 0)
    }
}

/// 新建 Bot 浮动菜单（与 `+`、`@`、`⌘K` 共用同一套无三角 Liquid Glass 菜单规范，支持 ↑↓ / ⌃P ⌃N / ↩ / Esc）
struct NewBotAgentPopover: View {
    let agents: [ExternalAgent]
    let selectedIndex: Int
    let onHoverIndex: (Int) -> Void
    let onSelect: (ExternalAgent) -> Void
    /// 新建群聊（Bot 不足 2 个时为空，不显示该行）
    let onNewGroup: (() -> Void)?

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

            if let onNewGroup {
                Divider()
                    .padding(.vertical, DS.Spacing.xs)
                Button(action: onNewGroup) {
                    HStack(spacing: DS.Spacing.md) {
                        Image(systemName: "person.3.fill")
                            .font(.callout)
                            .frame(width: 22, height: 22)
                        Text(L("新建群聊", "New Group"))
                            .font(.body)
                            .foregroundStyle(.primary)
                        Spacer(minLength: DS.Spacing.md)
                    }
                    .popoverRowSurface(isSelected: selectedIndex == agents.count)
                }
                .buttonStyle(.plain)
                .onHover { if $0 { onHoverIndex(agents.count) } }
            }
        }
        .padding(DS.Popover.containerPadding)
        .frame(width: 192)
    }
}

// MARK: - 顶部当前 Bot 信息胶囊

/// 工具栏居中的当前 Bot 胶囊内容：头像（右下角状态徽标）+ 名称 + 已启用定时任务 / 活跃子 Agent 计数
struct BotSessionHeader: View {
    let bot: Bot
    let status: BotRuntimeStatus
    let agentName: String?
    var activeSubagentCount: Int = 0
    var enabledScheduleCount: Int = 0
    var scheduleAlertLevel: ScheduleAlertLevel? = nil
    var scheduleAlertSummary: String? = nil

    private static let avatarSize: CGFloat = 24
    /// 告警胶囊浅底不透明度
    private static let alertBadgeFillOpacity: Double = 0.14

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            // 胶囊在玻璃容器内，伸出的部分会被玻璃盖住，鹿鹿整个缩进头像位
            BotAvatar(bot: bot, size: Self.avatarSize, overflows: false)
                .overlay(alignment: .bottomTrailing) {
                    BotStatusBadge(state: status.state, avatarSize: Self.avatarSize, isLead: bot.isLead)
                }
            Text(bot.name)
                .font(.body.weight(.semibold))
                .lineLimit(1)
                .fixedSize()
            if enabledScheduleCount > 0 || scheduleAlertLevel != nil {
                HStack(spacing: 3) {
                    Image(systemName: enabledScheduleCount > 0 ? "clock.fill" : "clock.badge.exclamationmark.fill")
                        .font(.caption2.weight(.semibold))
                    if enabledScheduleCount > 0 {
                        Text("\(enabledScheduleCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                    }
                }
                .foregroundStyle(scheduleBadgeForeground)
                .padding(.horizontal, DS.Spacing.sm)
                .padding(.vertical, 2)
                .background(scheduleBadgeBackground, in: Capsule())
            }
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

    private var scheduleBadgeForeground: Color {
        switch scheduleAlertLevel {
        case .error: return .red
        case .warning: return .orange
        case nil: return BrandTheme.accent
        }
    }

    private var scheduleBadgeBackground: AnyShapeStyle {
        switch scheduleAlertLevel {
        case .error: return AnyShapeStyle(Color.red.opacity(Self.alertBadgeFillOpacity))
        case .warning: return AnyShapeStyle(Color.orange.opacity(Self.alertBadgeFillOpacity))
        case nil: return AnyShapeStyle(BrandTheme.subtleTintFill)
        }
    }

    private var helpText: String {
        var parts = [agentName, statusText].compactMap { $0 }
        if enabledScheduleCount > 0 {
            parts.append(L("\(enabledScheduleCount) 个定时任务已启用", "\(enabledScheduleCount) scheduled tasks enabled"))
        }
        if let scheduleAlertSummary, !scheduleAlertSummary.isEmpty {
            parts.append(scheduleAlertSummary)
        }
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
