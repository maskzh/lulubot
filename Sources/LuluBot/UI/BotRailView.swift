import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 左侧 Bot 头像栏

/// 主窗口左侧常驻头像栏：上方滚动跨服务器 Bot 列表（置顶优先 + 最近更新时间倒序混排）与「+」新建按钮，底部常驻「制品 / 已归档项目 / 快捷键 / 应用设置」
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
    /// 底部「已归档项目」只读 popover 是否展开
    @State private var showsArchivedProjects = false

    var body: some View {
        let projectItems = state.activeProjectItems
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: DS.Spacing.lg) {
                    ForEach(state.sortedConversationItems, id: \.ref) { item in
                        railItem(item)
                    }

                    if !projectItems.isEmpty {
                        Divider()
                            .overlay(DS.Stroke.subtleBorder)
                            .padding(.horizontal, DS.Spacing.lg)
                        ForEach(projectItems, id: \.id) { item in
                            projectRailItem(item)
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
                        .nativeMenuAnchor(newBotMenuAnchor)
                        .accessibilityLabel(isNewBotMenuPresented ? L("关闭新建菜单", "Close New Menu") : L("新建", "New"))
                        .help(isNewBotMenuPresented ? L("关闭菜单 (Esc)", "Close Menu (Esc)") : L("新建 Bot 或项目", "New Bot or Project"))
                    }
                    .padding(.top, DS.Spacing.xxs)
                }
                .padding(.vertical, DS.Spacing.md)
                .frame(maxWidth: .infinity)
            }
            .scrollIndicators(.never)
            .scrollEdgeEffectStyle(.soft, for: .all)

            // 侧边栏底部固定辅助入口：制品 + 已归档项目 + 快捷键 + 应用设置
            VStack(spacing: DS.Spacing.xs) {
                RailUtilityButton(
                    symbol: "square.grid.2x2",
                    accessibilityLabel: L("制品", "Artifacts"),
                    help: L("制品", "Artifacts"),
                    isSelected: state.mainDestination == .artifacts
                ) {
                    state.openArtifacts()
                }

                RailUtilityButton(
                    symbol: "archivebox",
                    accessibilityLabel: L("已归档项目", "Archived Projects"),
                    help: L("已归档项目", "Archived Projects")
                ) {
                    showsArchivedProjects.toggle()
                }
                .popover(isPresented: $showsArchivedProjects, arrowEdge: .trailing) {
                    ArchivedProjectsView(
                        items: state.archivedProjectItems,
                        serverName: { state.serverTitle(for: $0.connection.id) }
                    ) { item in
                        showsArchivedProjects = false
                        state.openArchivedProject(item)
                    }
                    .frame(width: DS.Layout.popoverWidth)
                    .frame(maxHeight: DS.Layout.popoverMaxHeight)
                }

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
                state: mirror.listBadgeState(for: bot),
                unreadCount: mirror.unreadCount(forBot: bot),
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .help(shortcutHelp(for: item))
        .environment(\.remoteFiles, connection.session.remoteFiles)
        .nativeContextActions { railMenuModel(for: item) }
    }

    /// 侧栏项目项：点击进入项目主页
    private func projectRailItem(_ item: ServerProjectItem<ConversationModels>) -> some View {
        let connection = item.connection
        let isSelected = state.selectedProject(on: connection)?.id == item.project.id
        return Button {
            state.openProjectHome(item.project.id, on: connection)
        } label: {
            SidebarProjectItem(
                isBusy: item.overview.isBusy,
                hasWaitingConfirmation: item.overview.hasWaitingConfirmation,
                unreadCount: item.overview.unreadCount,
                isSelected: isSelected
            )
        }
        .buttonStyle(.plain)
        .help(projectRailHelp(for: item))
        .environment(\.remoteFiles, connection.session.remoteFiles)
    }

    private func projectRailHelp(for item: ServerProjectItem<ConversationModels>) -> String {
        var parts = [item.project.name]
        if let lead = item.overview.leadName {
            parts.append(L("负责人：\(lead)", "Lead: \(lead)"))
        }
        if state.isMultiServer {
            parts.append(state.serverTitle(for: item.connection.id))
        }
        return parts.joined(separator: " · ")
    }

    /// 侧栏 Bot 项的右键菜单：新窗口、置顶 / 取消置顶、删除
    private func railMenuModel(for item: ServerConversationItem<ConversationModels>) -> MenuModel {
        let bot = item.target.bot
        let mirror = item.connection.session.mirror
        let pinned = mirror.isPinned(bot.id)
        // 私聊入口只承接同 Bot 的私聊话题，不把项目话题带入新话题
        let currentThreadId: String? = if let ref = state.selectedConversationRef,
                                         ref.serverId == item.connection.id,
                                         let target = mirror.target(for: ref.conversationId),
                                         target.bot.id == bot.id,
                                         target.thread.projectId == nil {
            ref.conversationId
        } else {
            nil
        }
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
                title: L("新建会话", "New Session"),
                icon: .systemImage("plus.bubble")
            ) {
                state.startNewThread(for: bot, from: currentThreadId ?? bot.id, on: item.connection)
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

/// 侧边栏底部辅助图标按钮（制品、已归档项目、快捷键、应用设置）：统一 32×32 圆形悬停反馈，视觉克制不抢主操作
private struct RailUtilityButton: View {
    let symbol: String
    let accessibilityLabel: String
    let help: String
    var isSelected: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(isSelected ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.primary))
                .frame(width: 32, height: 32)
                .background(isSelected ? BrandTheme.accent.opacity(0.14) : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .hoverIconButton()
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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

/// 头像栏中的项目项：圆角方形图标 + 等你确认橙点 / 忙碌 / 未读，选中时外圈强调色描边
struct SidebarProjectItem: View {
    let isBusy: Bool
    let hasWaitingConfirmation: Bool
    let unreadCount: Int
    let isSelected: Bool

    private static let ringWidth: CGFloat = DS.Stroke.selectionRing
    private static let ringGap: CGFloat = DS.Spacing.xxs
    /// 图标圆角（与选中环同心）
    private static let iconRadius: CGFloat = DS.Radius.lg
    /// 选中环外扩圆角
    private static var ringRadius: CGFloat { iconRadius + ringWidth + ringGap }

    private var size: CGFloat { BotRail.avatarSize }

    var body: some View {
        ProjectIcon(
            size: size,
            isBusy: isBusy,
            hasWaitingConfirmation: hasWaitingConfirmation,
            cornerRadius: Self.iconRadius
        )
            .padding(Self.ringWidth + Self.ringGap)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: Self.ringRadius, style: .continuous)
                        .strokeBorder(BrandTheme.accent, lineWidth: Self.ringWidth)
                }
            }
            .overlay(alignment: .topTrailing) {
                if unreadCount > 0 {
                    UnreadCountBadge(count: unreadCount)
                        .offset(x: DS.Spacing.xs, y: -DS.Spacing.xs)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: Self.ringRadius, style: .continuous))
            .hoverRow(in: RoundedRectangle(cornerRadius: Self.ringRadius, style: .continuous), isSelected: isSelected)
    }
}
