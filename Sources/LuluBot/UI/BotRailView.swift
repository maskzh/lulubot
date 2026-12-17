import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动跨服务器会话列表（置顶优先 + 最近更新时间倒序混排）与「+」新建按钮，底部常驻「快捷键 / 应用设置」
struct BotRail: View {
    @Bindable var state: AppState
    let isNewBotMenuPresented: Bool
    /// 「+」按钮的原生菜单锚点
    let newBotMenuAnchor: NativeMenuAnchorBox
    let onToggleNewBotMenu: () -> Void
    let onOpenWindow: (ConversationRef) -> Void
    let onRequestDelete: (Bot, ConversationRef, MacConnection) -> Void
    let onRequestDeleteGroup: (BotGroup, ConversationRef, MacConnection) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static var avatarSize: CGFloat { WindowLayout.railAvatarSize }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(state.sortedConversationItems, id: \.ref) { item in
                        railItem(item)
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

    private func railItem(_ item: ServerConversationItem<ConversationModels>) -> some View {
        let target = item.target
        let connection = item.connection
        let mirror = connection.session.mirror
        let isSelected = item.ref == state.selectedConversationRef
        let showServerBadge = state.isMultiServer && connection.id != ServerIdentifier.local
        return Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenWindow(item.ref)
            } else {
                state.selectConversation(item.ref)
            }
        } label: {
            switch target {
            case .bot(let bot):
                SidebarBotItem(
                    bot: bot,
                    state: mirror.status(of: bot).state,
                    unreadCount: mirror.unreadCount(for: bot.id),
                    isSelected: isSelected,
                    serverIcon: showServerBadge ? state.serverIcon(for: connection.id) : nil,
                    serverTitle: showServerBadge ? state.serverTitle(for: connection.id) : nil
                )
            case .group(let group):
                SidebarGroupItem(
                    members: mirror.members(of: group),
                    isBusy: !mirror.busyMembers(of: group).isEmpty,
                    unreadCount: mirror.unreadCount(for: group.id),
                    isSelected: isSelected,
                    serverIcon: showServerBadge ? state.serverIcon(for: connection.id) : nil,
                    serverTitle: showServerBadge ? state.serverTitle(for: connection.id) : nil
                )
            }
        }
        .buttonStyle(.plain)
        .help(shortcutHelp(for: item))
        .environment(\.remoteFiles, connection.session.remoteFiles)
        .nativeContextActions { railMenuModel(for: item) }
    }

    /// 侧栏会话项的右键菜单：新窗口、置顶 / 取消置顶、删除
    private func railMenuModel(for item: ServerConversationItem<ConversationModels>) -> MenuModel {
        let mirror = item.connection.session.mirror
        let pinted = mirror.isPinned(item.target.id)
        var elements: [MenuElement] = [
            .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(item.ref)
            },
            .action(title: pinted ? L("取消置顶", "Unpin") : L("置顶", "Pin"), icon: .systemImage(pinted ? "pin.slash" : "pin")) {
                if let request = mirror.togglePin(item.target.id) {
                    item.connection.session.perform(request)
                }
            }
        ]
        switch item.target {
        case .bot(let bot):
            if !bot.isLead {
                elements.append(.separator)
                elements.append(.action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                    onRequestDelete(bot, item.ref, item.connection)
                })
            }
        case .group(let group):
            elements.append(.separator)
            elements.append(.action(title: L("删除群聊", "Delete Group"), icon: .systemImage("trash"), role: .destructive) {
                onRequestDeleteGroup(group, item.ref, item.connection)
            })
        }
        return MenuModel(elements: elements)
    }

    private func shortcutHelp(for item: ServerConversationItem<ConversationModels>) -> String {
        let name = state.isMultiServer && item.connection.id != ServerIdentifier.local
            ? "\(item.target.name) · \(state.serverTitle(for: item.connection.id))"
            : item.target.name
        if let index = state.sortedConversationItems.firstIndex(where: { $0.ref == item.ref }), index < 9 {
            return "\(name)（⌘\(index + 1)）"
        }
        return name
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

/// 头像栏中的一项：头像 + 状态圆点/未读数字（层级高于选中描边），选中时外圈强调色描边，多服时左下角标所属服务器图标
struct SidebarBotItem: View {
    let bot: Bot
    let state: BotRuntimeState
    let unreadCount: Int
    let isSelected: Bool
    var serverIcon: ServerIcon? = nil
    var serverTitle: String? = nil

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
            .overlay(alignment: .bottomLeading) {
                if let serverIcon {
                    ServerCornerBadge(icon: serverIcon, title: serverTitle, inset: Self.ringInset)
                }
            }
            .contentShape(Circle())
            // 悬停时选中圈位置露出一圈浅底
            .hoverRow(in: Circle(), isSelected: isSelected)
    }
}

/// 多服务器时会话头像左下角的服务器图标角标（克制中性底色，不抢状态与未读徽标）
struct ServerCornerBadge: View {
    let icon: ServerIcon
    let title: String?
    let inset: CGFloat

    var body: some View {
        Image(systemName: icon.symbolName)
            .font(.system(size: DS.FontSize.xs, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: DS.Avatar.xs, height: DS.Avatar.xs)
            .background(DS.Surface.avatarNeutralFill, in: Circle())
            .overlay {
                Circle().strokeBorder(DS.Stroke.subtleBorder, lineWidth: DS.Stroke.hairline)
            }
            .padding(inset)
            .accessibilityLabel(title ?? "")
            .help(title ?? "")
    }
}
