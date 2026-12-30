import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏项目父行（活跃与已归档共用）：项目图标 + 名称 + 未读 + 悬停展开的右侧操作与折叠指示
struct SidebarProjectParentRow: View {
    let data: ProjectListItemData
    let isSelected: Bool
    let isExpanded: Bool
    let isProjectActive: Bool
    let helpText: String
    let newThreadMenuAnchor: NativeMenuAnchorBox
    let onToggleExpand: () -> Void
    let onOpenWindow: () -> Void
    let onNewThread: () -> Void
    let onShowInfo: () -> Void

    /// 行悬停态：仅控制右侧辅助操作与折叠指示显隐
    @State private var isHovering = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                if NSApp.currentEvent?.clickCount == 2 {
                    onOpenWindow()
                } else {
                    onToggleExpand()
                }
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    ProjectIcon(
                        name: data.project.name,
                        size: SidebarMetrics.projectTreeAvatarSize,
                        hasWaitingConfirmation: data.hasWaitingConfirmation
                    )
                    Text(data.project.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        // 图标与项目名间距 8pt（外层 xs 4pt 再加 xs 4pt）
                        .padding(.leading, DS.Spacing.xs)
                    // 未读红点紧跟项目名，与右侧快捷按钮保持舒适间距，长标题正常截断
                    if data.unreadCount > 0 {
                        UnreadCountBadge(count: data.unreadCount)
                    }
                    Spacer(minLength: DS.Spacing.xs)
                }
                .padding(.leading, SidebarMetrics.rowHorizontalPadding)
                .padding(.vertical, SidebarMetrics.rowVerticalPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(helpText)

            trailingAccessories
        }
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
        .onHover { isHovering = $0 }
    }

    /// 右侧辅助区：悬停显示「+ / ⓘ」，折叠指示折叠时常驻、展开时仅悬停显示，始终锚定最右端
    private var trailingAccessories: some View {
        HStack(spacing: DS.Spacing.xxs) {
            if isHovering {
                if isProjectActive {
                    Button(action: onNewThread) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverIconButton()
                    .nativeMenuAnchor(newThreadMenuAnchor)
                    .accessibilityLabel(L("新建会话", "New Session"))
                    .help(L("新建会话", "New Session"))
                }
                Button(action: onShowInfo) {
                    Image(systemName: "info.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .accessibilityLabel(L("项目信息", "Project Info"))
                .help(L("项目信息", "Project Info"))
            }
            if isHovering || !isExpanded {
                Button(action: onToggleExpand) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.tertiary)
                        .frame(width: SidebarMetrics.projectTreeDisclosureWidth, height: DS.Control.smallIconButtonSize)
                        .contentShape(Rectangle())
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .buttonStyle(.plain)
                .hoverTextButton()
                .accessibilityLabel(isExpanded ? L("折叠", "Collapse") : L("展开", "Expand"))
            }
        }
        .padding(.trailing, DS.Spacing.xs)
        .animation(DS.Motion.hover, value: isHovering)
        .animation(DS.Motion.hover, value: isExpanded)
    }
}

/// 项目树父行单元格：自身订阅项目概览与折叠状态，不依赖表格整表刷新
struct SidebarProjectCell: View {
    let state: AppState
    let home: ProjectHomeRef
    let isArchived: Bool
    let treeState: SidebarTreeStateModel
    let onOpenWindow: () -> Void
    let onShowInfo: () -> Void

    @State private var newThreadMenuAnchor = NativeMenuAnchorBox()

    var body: some View {
        if let connection = state.pool.connection(for: home.serverId),
           let project = connection.session.mirror.project(id: home.projectId),
           let overview = connection.session.mirror.projectOverview(projectId: home.projectId) {
            let item = ServerProjectItem(connection: connection, project: project, overview: overview)
            let data = item.listItem
            let isProjectActive = project.status == .active
            let isExpanded = isArchived
                ? treeState.expandedArchivedKeys.contains(home.compositeKey)
                : state.isProjectExpanded(home)
            let isSelected = state.mainProjectHome?.compositeKey == home.compositeKey && state.selectedConversationRef == nil
            SidebarProjectParentRow(
                data: data,
                isSelected: isSelected,
                isExpanded: isExpanded,
                isProjectActive: isProjectActive,
                helpText: helpText(data: data, connection: connection),
                newThreadMenuAnchor: newThreadMenuAnchor,
                onToggleExpand: {
                    if isArchived {
                        treeState.toggleArchived(home)
                    } else {
                        state.toggleProjectExpanded(home)
                    }
                },
                onOpenWindow: onOpenWindow,
                onNewThread: { presentNewThread(on: connection, projectId: project.id) },
                onShowInfo: onShowInfo
            )
        } else {
            Color.clear
        }
    }

    private func helpText(data: ProjectListItemData, connection: MacConnection) -> String {
        var parts = [data.project.name, data.cleanSubtitle]
        if state.isMultiServer { parts.append(state.serverTitle(for: connection.id)) }
        return parts.joined(separator: " · ")
    }

    /// 点项目行「+」：单成员直接开草稿，多成员在按钮下方弹出原生成员菜单
    private func presentNewThread(on connection: MacConnection, projectId: String) {
        let members = connection.session.mirror.members(of: projectId)
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            openDraft(botId: bot.id, on: connection, projectId: projectId)
            return
        }
        NativeMenuPresenter.present(
            ProjectNewThreadMenu.model(members: members, remoteFiles: connection.session.remoteFiles) { bot in
                openDraft(botId: bot.id, on: connection, projectId: projectId)
            },
            from: newThreadMenuAnchor,
            placement: .belowTrailing
        )
    }

    /// 为指定成员展开项目并开启懒创建草稿会话
    private func openDraft(botId: String, on connection: MacConnection, projectId: String) {
        state.expandProject(home)
        state.startProjectDraft(projectId: projectId, botId: botId, on: connection)
    }
}

/// 项目下会话子行单元格：复用项目独立窗口同一行视图（右键菜单由表格统一提供）
struct SidebarProjectThreadCell: View {
    let state: AppState
    let home: ProjectHomeRef
    let threadId: String

    var body: some View {
        if let connection = state.pool.connection(for: home.serverId),
           let project = connection.session.mirror.project(id: home.projectId),
           let row = connection.session.mirror.projectWindowRows(projectId: home.projectId).first(where: { $0.id == threadId }) {
            let ref = ConversationRef(serverId: connection.id, conversationId: row.id)
            ProjectWindowThreadRow(
                row: row,
                isSelected: state.selectedConversationRef == ref,
                isProjectActive: project.status == .active,
                onSelect: { state.selectConversation(ref) },
                onComplete: {
                    Task { @MainActor in _ = await connection.session.closeThread(threadId: row.thread.id) }
                },
                menu: nil
            )
            .equatable()
            .environment(\.remoteFiles, connection.session.remoteFiles)
        } else {
            Color.clear
        }
    }
}

/// 项目展开后暂无会话占位行
struct SidebarProjectEmptyRow: View {
    var body: some View {
        Text(L("暂无会话", "No Sessions"))
            .font(.subheadline)
            .foregroundStyle(.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, DS.Spacing.xs)
    }
}

/// 已归档分区折叠头行：展开 / 折叠已归档项目列表
struct SidebarArchivedHeaderRow: View {
    let count: Int
    let isExpanded: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: DS.Spacing.xs) {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                Text(L("已归档 (\(count))", "Archived (\(count))"))
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverTextButton()
        .padding(.top, DS.Spacing.sm)
        .accessibilityLabel(L("已归档 (\(count))", "Archived (\(count))"))
        .accessibilityValue(isExpanded ? L("已展开", "Expanded") : L("已折叠", "Collapsed"))
    }
}

/// 已归档分区折叠头单元格：数量与展开状态实时读取共享状态
struct SidebarArchivedHeaderCell: View {
    let state: AppState
    let treeState: SidebarTreeStateModel

    var body: some View {
        SidebarArchivedHeaderRow(
            count: state.filteredArchivedProjectItems.count,
            isExpanded: treeState.showsArchived,
            onToggle: { treeState.showsArchived.toggle() }
        )
    }
}
