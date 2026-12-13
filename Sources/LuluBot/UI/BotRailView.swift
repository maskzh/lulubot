import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动会话列表（Bot 与群聊混排，可拖拽排序）与「+」新建按钮，底部常驻「快捷键 / 应用设置」
struct BotRail: View {
    @Bindable var state: AppState
    let isNewBotMenuPresented: Bool
    /// 「+」按钮的原生菜单锚点
    let newBotMenuAnchor: NativeMenuAnchorBox
    let onToggleNewBotMenu: () -> Void
    let onOpenWindow: (ChatTarget) -> Void
    let onRequestDelete: (Bot) -> Void
    let onRequestDeleteGroup: (BotGroup) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static var avatarSize: CGFloat { WindowLayout.railAvatarSize }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 正在拖动排序的会话
    @State private var draggingId: String?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(state.railTargets) { target in
                        railItem(target)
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
                        .nativeMenuAnchor(newBotMenuAnchor)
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
                    unreadCount: state.unreadCount(for: bot.id),
                    isSelected: bot.id == state.selectedTarget?.id
                )
            case .group(let group):
                SidebarGroupItem(
                    members: state.members(of: target),
                    isBusy: !state.busyMembers(of: group).isEmpty,
                    unreadCount: state.unreadCount(for: group.id),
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
        .nativeContextActions { railMenuModel(for: target) }
    }

    /// 侧栏会话项的右键菜单：窗口入口、终端 / Rex、新话题、已读状态与删除
    private func railMenuModel(for target: ChatTarget) -> MenuModel {
        var elements: [MenuElement] = [
            .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(target)
            }
        ]
        if let bot = target.bot {
            switch state.sessionTerminalEntry {
            case .rex:
                elements.append(.action(title: L("在 Rex 中打开会话", "Open Session in Rex"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openInRex(for: bot)
                })
            case .terminal:
                elements.append(.action(title: L("在终端中打开会话", "Open Session in Terminal"), icon: .systemImage(SessionTerminalEntry.symbolName)) {
                    state.openAttachInTerminal(for: bot)
                })
            }
            elements.append(.action(title: L("开启新话题", "New Topic"), icon: .systemImage("plus.bubble")) {
                state.resetBotContext(bot)
            })
        }
        if state.unreadCount(for: target.id) > 0 {
            elements.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                state.markRead(conversationId: target.id)
            })
        } else if state.canMarkUnread(target.id) {
            elements.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                state.markUnread(conversationId: target.id)
            })
        }
        switch target {
        case .bot(let bot):
            if !bot.isLead {
                elements.append(.action(title: L("设为 Lead", "Set as Lead"), icon: .systemImage("star")) {
                    state.makeLead(bot)
                })
                elements.append(.separator)
                elements.append(.action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                    onRequestDelete(bot)
                })
            }
        case .group(let group):
            elements.append(.separator)
            elements.append(.action(title: L("删除群聊", "Delete Group"), icon: .systemImage("trash"), role: .destructive) {
                onRequestDeleteGroup(group)
            })
        }
        return MenuModel(elements: elements)
    }

    private func shortcutHelp(for target: ChatTarget) -> String {
        if let index = state.railTargets.firstIndex(where: { $0.id == target.id }), index < 9 {
            return "\(target.name)（⌘\(index + 1)）"
        }
        return target.name
    }
}

/// 拖动排序：拖过其他会话时实时换位
private struct RailDropDelegate: DropDelegate {
    let target: ChatTarget
    let state: AppState
    @Binding var draggingId: String?

    func dropEntered(info: DropInfo) {
        guard let id = draggingId else { return }
        withAnimation(DS.Motion.quick) { state.moveRail(id, onto: target) }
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

/// 头像栏中的一项：头像 + 状态圆点/未读数字（层级高于选中描边），选中时外圈强调色描边
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let unreadCount: Int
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
            // 徽标绘制在选中环之上（连同选中环一起镂空）；挂在外框上后向内收回留白，保持以头像圆周定位
            .botStatusBadge(
                state: state,
                avatarSize: size,
                isLead: bot.isLead,
                unreadCount: unreadCount,
                inset: Self.ringInset
            )
            .contentShape(Circle())
            // 悬停时选中圈位置露出一圈浅底
            .hoverRow(in: Circle(), isSelected: isSelected)
    }

}
