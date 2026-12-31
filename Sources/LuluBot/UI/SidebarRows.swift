import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏对话行（紧凑桌面排版）：头像 + 状态徽标、名称、Agent 图标、模型 / 定时标签、置顶图钉、时间、摘要与未读
/// 右键菜单由侧栏表格统一提供，行本身不再挂载 `NativeContextMenuOverlay`
struct SidebarConversationRow: View, Equatable {
    let data: ConversationListItemData
    let ref: ConversationRef
    let isSelected: Bool
    let showsServerName: Bool
    let serverName: String
    let help: String
    let onSelect: @MainActor () -> Void
    let onOpenWindow: @MainActor () -> Void

    /// 仅按展示数据比较，流式刷新时未变化的行跳过重建（闭包不参与比较）
    nonisolated static func == (lhs: SidebarConversationRow, rhs: SidebarConversationRow) -> Bool {
        lhs.data == rhs.data
            && lhs.ref == rhs.ref
            && lhs.isSelected == rhs.isSelected
            && lhs.showsServerName == rhs.showsServerName
            && lhs.serverName == rhs.serverName
            && lhs.help == rhs.help
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        Button {
            if NSApp.currentEvent?.clickCount == 2 {
                onOpenWindow()
            } else {
                onSelect()
            }
        } label: {
            rowContent
        }
        .buttonStyle(.plain)
        .help(help)
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            BotAvatar(bot: data.bot, size: SidebarMetrics.chatListAvatarSize, status: data.badgeState)
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    HStack(alignment: .center, spacing: DS.Spacing.xs) {
                        Text(data.bot.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if let agent = data.agent {
                            AgentBrandIcon(agent: agent, size: SidebarMetrics.agentIconSize)
                                .accessibilityLabel(agent.name)
                        }
                        if let summary = data.modelSummary {
                            BotModelTag(summary: summary)
                        }
                        BotScheduleBadge(
                            enabledCount: data.enabledScheduleCount,
                            alertLevel: data.scheduleAlertLevel
                        )
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if data.isPinned || data.lastActivity != nil {
                        HStack(spacing: DS.Spacing.xxs) {
                            if data.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .accessibilityLabel(L("已置顶", "Pinned"))
                            }
                            if let date = data.lastActivity {
                                Text(ChatTimeFormat.listStamp(date))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        .fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(data.subtitle)
                        .foregroundStyle(.secondary)
                        .fixedPreviewLines(SidebarMetrics.previewLineLimit, font: .subheadline)
                    if data.unreadCount > 0 {
                        UnreadCountBadge(count: data.unreadCount)
                    }
                }
            }
        }
        .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
        .padding(.vertical, SidebarMetrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(shape)
    }
}

/// 侧栏活跃项目行：圆角方形图标（等你确认橙点 / 忙碌点）、名称、负责人与成员数、汇总、活跃时间与未读
/// 右键菜单由侧栏表格统一提供，行本身不再挂载 `NativeContextMenuOverlay`
struct SidebarProjectRow: View, Equatable {
    let data: ProjectListItemData
    let isSelected: Bool
    let showsServerName: Bool
    let serverName: String
    let onSelect: () -> Void

    nonisolated static func == (lhs: SidebarProjectRow, rhs: SidebarProjectRow) -> Bool {
        lhs.data == rhs.data
            && lhs.isSelected == rhs.isSelected
            && lhs.showsServerName == rhs.showsServerName
            && lhs.serverName == rhs.serverName
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        Button(action: onSelect) {
            rowContent
        }
        .buttonStyle(.plain)
        .help(helpText)
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
    }

    private var helpText: String {
        var parts = [data.project.name, data.cleanSubtitle]
        if showsServerName { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: DS.Spacing.lg) {
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(data.project.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if data.hasWaitingConfirmation { ProjectWaitingDot() }
                    Spacer(minLength: DS.Spacing.xxs)
                    if let date = data.latestActivity {
                        Text(ChatTimeFormat.listStamp(date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(data.cleanSubtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if data.unreadCount > 0 {
                        UnreadCountBadge(count: data.unreadCount)
                    }
                }
            }
        }
        .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
        .padding(.vertical, SidebarMetrics.rowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(shape)
    }
}

/// 侧栏制品筛选行：图标 + 标题 + 可选计数，选中铺共享选中底
struct SidebarFilterRow: View {
    let icon: String
    let title: String
    let count: Int?
    let isSelected: Bool
    let action: () -> Void

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Spacing.md) {
                Image(systemName: icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                    .frame(width: DS.Avatar.sm, height: DS.Avatar.sm)
                Text(title)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: DS.Spacing.xs)
                if let count {
                    Text("\(count)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// 侧栏列表空态提示：图标 + 一句话（不占用主区）
struct SidebarEmptyHint: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: DS.Spacing.sm) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(.tertiary)
            Text(title)
                .font(.headline)
                .foregroundStyle(.secondary)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, DS.Spacing.section)
        .padding(.top, DS.Spacing.xxxl)
        .frame(maxWidth: .infinity)
    }
}
