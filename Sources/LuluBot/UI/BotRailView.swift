import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动跨服务器 Bot 列表（置顶优先 + 最近更新时间倒序混排）与「+」新建按钮，底部常驻「快捷键 / 应用设置」
/// 多话题的 Bot 可展开显示其开放话题（默认话题置顶，其余按最近活跃倒序）
struct BotRail: View {
    @Bindable var state: AppState
    let isNewBotMenuPresented: Bool
    /// 「+」按钮的原生菜单锚点
    let newBotMenuAnchor: NativeMenuAnchorBox
    let onToggleNewBotMenu: () -> Void
    let onOpenWindow: (ConversationRef) -> Void
    let onRequestDelete: (Bot, ConversationRef, MacConnection) -> Void
    let onShowShortcuts: () -> Void
    let onOpenSettings: () -> Void

    /// 头像直径（配合 99pt 侧栏，含 4pt 描边外径 58pt，左右各留 20.5pt 与红绿灯 20pt 边距对齐）
    static var avatarSize: CGFloat { WindowLayout.railAvatarSize }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 已展开话题列表的 Bot（键为 `ConversationRef.compositeKey`）
    @State private var expandedBotKeys: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(state.sortedConversationItems, id: \.ref) { item in
                        railSection(item)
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

    @ViewBuilder
    private func railSection(_ item: ServerConversationItem<ConversationModels>) -> some View {
        let bot = item.target.bot
        let mirror = item.connection.session.mirror
        let threads = mirror.openThreads(for: bot.id)
        let key = item.ref.compositeKey
        let isExpanded = expandedBotKeys.contains(key)
        VStack(spacing: DS.Spacing.xs) {
            railItem(item)
            if threads.count > 1 {
                Button {
                    if isExpanded {
                        expandedBotKeys.remove(key)
                    } else {
                        expandedBotKeys.insert(key)
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                        .frame(width: 22, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? L("收起话题", "Collapse Topics") : L("展开话题", "Expand Topics"))
                .help(isExpanded ? L("收起话题", "Collapse Topics") : L("展开话题", "Expand Topics"))
                if isExpanded {
                    ForEach(threads, id: \.id) { thread in
                        threadRow(thread, bot: bot, connection: item.connection)
                    }
                }
            }
        }
    }

    private func railItem(_ item: ServerConversationItem<ConversationModels>) -> some View {
        let bot = item.target.bot
        let connection = item.connection
        let mirror = connection.session.mirror
        let selectedThread = state.selectedConversationRef.flatMap { ref in
            ref.serverId == connection.id ? mirror.target(for: ref.conversationId) : nil
        }
        let isSelected = selectedThread?.bot.id == bot.id
        return Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenWindow(item.ref)
            } else {
                state.selectConversation(item.ref)
            }
        } label: {
            SidebarBotItem(
                bot: bot,
                state: mirror.status(of: bot).state,
                unreadCount: mirror.unreadCount(forBot: bot),
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .help(shortcutHelp(for: item))
        .environment(\.remoteFiles, connection.session.remoteFiles)
        .nativeContextActions { railMenuModel(for: item) }
    }

    private func threadRow(_ thread: Thread, bot: Bot, connection: MacConnection) -> some View {
        let mirror = connection.session.mirror
        let ref = ConversationRef(serverId: connection.id, conversationId: thread.id)
        let isSelected = state.selectedConversationRef == ref
        let status = mirror.status(of: thread, bot: bot)
        let unread = mirror.unreadCount(for: thread.id)
        return Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenWindow(ref)
            } else {
                state.selectConversation(ref)
            }
        } label: {
            SidebarThreadRow(
                thread: thread,
                isBusy: status.state == .working || status.state == .blocked,
                unreadCount: unread,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .help(thread.title)
        .nativeContextActions {
            var elements: [MenuElement] = [
                .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                    onOpenWindow(ref)
                }
            ]
            if !thread.isDefault {
                elements.append(.separator)
                elements.append(.action(title: L("关闭话题", "Close Topic"), icon: .systemImage("xmark.circle"), role: .destructive) {
                    state.closeThread(thread, on: connection)
                })
            }
            return MenuModel(elements: elements)
        }
    }

    /// 侧栏 Bot 项的右键菜单：新窗口、置顶 / 取消置顶、删除
    private func railMenuModel(for item: ServerConversationItem<ConversationModels>) -> MenuModel {
        let bot = item.target.bot
        let mirror = item.connection.session.mirror
        let pinned = mirror.isPinned(bot.id)
        var elements: [MenuElement] = [
            .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                onOpenWindow(item.ref)
            },
            .action(title: pinned ? L("取消置顶", "Unpin") : L("置顶", "Pin"), icon: .systemImage(pinned ? "pin.slash" : "pin")) {
                if let request = mirror.togglePin(bot.id) {
                    item.connection.session.perform(request)
                }
            },
            .action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble"),
                isEnabled: mirror.canStartNewTopic(forThread: bot.id)
            ) {
                state.startNewTopic(for: bot, from: bot.id, on: item.connection)
            }
        ]
        if !bot.isLead {
            elements.append(.separator)
            elements.append(.action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                onRequestDelete(bot, item.ref, item.connection)
            })
        }
        return MenuModel(elements: elements)
    }

    private func shortcutHelp(for item: ServerConversationItem<ConversationModels>) -> String {
        let bot = item.target.bot
        var parts: [String] = [bot.name]
        if let summary = item.connection.session.mirror.modelSummary(for: bot) {
            parts.append(summary.detailLabel)
        }
        if state.isMultiServer && item.connection.id != ServerIdentifier.local {
            parts.append(state.serverTitle(for: item.connection.id))
        }
        let label = parts.joined(separator: " · ")
        if let index = state.sortedConversationItems.firstIndex(where: { $0.ref == item.ref }), index < 9 {
            return "\(label)（⌘\(index + 1)）"
        }
        return label
    }
}

/// 侧栏中展开显示的话题行：标题 + 忙闲 / 未读标记
private struct SidebarThreadRow: View {
    let thread: Thread
    let isBusy: Bool
    let unreadCount: Int
    let isSelected: Bool

    var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            Circle()
                .fill(isBusy ? BrandTheme.accent : Color.secondary.opacity(0.35))
                .frame(width: 5, height: 5)
            Text(thread.title)
                .font(.caption2)
                .lineLimit(1)
                .truncationMode(.tail)
                .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
            if unreadCount > 0 {
                Text("\(unreadCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(BrandTheme.accent)
            }
        }
        .padding(.horizontal, DS.Spacing.xs)
        .padding(.vertical, DS.Spacing.xxs)
        .frame(maxWidth: 76, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                .fill(isSelected ? BrandTheme.subtleTintFill : AnyShapeStyle(Color.clear))
        )
        .contentShape(Rectangle())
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
