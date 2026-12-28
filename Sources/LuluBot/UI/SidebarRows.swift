import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏对话行（紧凑桌面排版）：头像 + 状态徽标、名称、Agent 图标、模型 / 定时标签、置顶图钉、时间、摘要与未读
struct SidebarConversationRow: View, Equatable {
    let data: ConversationListItemData
    let ref: ConversationRef
    let isSelected: Bool
    let showsServerName: Bool
    let serverName: String
    let help: String
    let onSelect: @MainActor () -> Void
    let onOpenWindow: @MainActor () -> Void
    let menu: @MainActor () -> MenuModel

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
        .nativeContextActions(menu)
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: DS.Spacing.md) {
            BotAvatar(bot: data.bot, size: SidebarMetrics.avatarSize, status: data.badgeState)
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
                HStack(alignment: .top, spacing: DS.Spacing.xs) {
                    Text(data.subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineSpacing(DS.Spacing.xxs)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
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

/// 侧栏活跃项目行：圆角方形图标（等你确认橙点 / 忙碌点）、名称、负责人与成员数、汇总、活跃时间与未读
struct SidebarProjectRow: View, Equatable {
    let data: ProjectListItemData
    let isSelected: Bool
    let showsServerName: Bool
    let serverName: String
    let onSelect: () -> Void
    /// 双击项目行或右键「在新窗口中打开」：打开项目独立窗口（搜索结果等无入口场景传 nil）
    let onOpenWindow: (() -> Void)?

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
        Button {
            if NSApp.currentEvent?.clickCount == 2, let onOpenWindow {
                onOpenWindow()
            } else {
                onSelect()
            }
        } label: {
            rowContent
        }
        .buttonStyle(.plain)
        .help(helpText)
        .nativeContextActions {
            guard let onOpenWindow else { return MenuModel(elements: []) }
            return MenuModel(elements: [
                .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                    onOpenWindow()
                },
            ])
        }
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
    }

    private var helpText: String {
        var parts = [data.project.name, data.subtitle, data.secondarySubtitle]
        if showsServerName { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }

    private var rowContent: some View {
        HStack(alignment: .top, spacing: DS.Spacing.md) {
            ProjectIcon(
                size: SidebarMetrics.avatarSize,
                isBusy: data.isBusy,
                hasWaitingConfirmation: data.hasWaitingConfirmation,
                cornerRadius: DS.Radius.sm
            )
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(data.project.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: DS.Spacing.xxs)
                    if let date = data.latestActivity {
                        Text(ChatTimeFormat.listStamp(date))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                Text(data.subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(data.secondarySubtitle)
                        .font(.subheadline)
                        .foregroundStyle(data.hasWaitingConfirmation ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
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

/// 侧栏已归档项目行：紧凑单行，点击进入只读项目主页，双击在项目独立窗口中打开
struct SidebarArchivedProjectRow: View {
    let data: ProjectListItemData
    let serverName: String
    let onOpenWindow: () -> Void
    let onSelect: () -> Void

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
            HStack(alignment: .center, spacing: DS.Spacing.md) {
                ProjectIcon(size: DS.Avatar.md, cornerRadius: DS.Radius.xs)
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(data.project.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(ProjectSubtitle.forArchived(overview: data.overview, serverName: serverName))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: DS.Spacing.xxs)
                if let date = data.project.archivedAt {
                    Text(ChatTimeFormat.listStamp(date))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(data.project.name)
        .nativeContextActions {
            MenuModel(elements: [
                .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                    onOpenWindow()
                },
            ])
        }
        .hoverSidebarRow(in: shape, isSelected: false)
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

/// 侧栏搜索结果中的制品行：类型图标 + 标题 + 类型 / Bot / 服务器摘要
struct SidebarArtifactRow: View {
    let entry: ArtifactEntry<ConversationModels>
    let showsServerName: Bool

    private var subtitle: String {
        let presentation = ArtifactPresentation(kind: entry.meta.kind)
        let parts: [String] = [
            presentation.kindLabel,
            entry.meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
            showsServerName ? entry.serverName : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: DS.Spacing.md) {
            Image(systemName: ArtifactPresentation(kind: entry.meta.kind).symbolName)
                .font(.callout.weight(.medium))
                .foregroundStyle(BrandTheme.accent)
                .frame(width: SidebarMetrics.avatarSize, height: SidebarMetrics.avatarSize)
                .background(DS.Surface.artifactCoverFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(entry.meta.title.isEmpty ? entry.meta.id : entry.meta.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
        .padding(.vertical, SidebarMetrics.rowVerticalPadding)
        .contentShape(Rectangle())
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
