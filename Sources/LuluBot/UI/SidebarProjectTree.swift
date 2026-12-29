import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 侧栏项目会话树：活跃项目默认展开、可折叠到会话子行，底部附默认折叠的已归档分区
struct SidebarProjectList: View {
    @Bindable var state: AppState
    /// 双击项目行 / 右键「在新窗口中打开」的项目独立窗口入口
    let onOpenProjectWindow: (ProjectHomeRef) -> Void

    /// 已归档分区是否展开
    @State private var showsArchived = false
    /// 用户手动展开的已归档项目键（已归档项目默认折叠，展开查看只读历史会话）
    @State private var expandedArchivedKeys: Set<String> = []

    var body: some View {
        let active = state.filteredActiveProjectItems
        let archived = state.filteredArchivedProjectItems
        ScrollView {
            LazyVStack(spacing: SidebarMetrics.rowSpacing) {
                if active.isEmpty && archived.isEmpty {
                    SidebarEmptyHint(
                        symbol: "folder.badge.plus",
                        title: L("还没有项目", "No Projects Yet"),
                        message: L("点右上角 + 新建一个项目", "Click + at the top to create a project")
                    )
                }
                ForEach(active, id: \.id) { item in
                    let home = ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id)
                    SidebarProjectNode(
                        state: state,
                        item: item,
                        isExpanded: state.isProjectExpanded(home),
                        isSelected: isProjectSelected(home),
                        onToggleExpand: { state.toggleProjectExpanded(home) },
                        onOpenWindow: { onOpenProjectWindow(home) }
                    )
                }
                if !archived.isEmpty {
                    archivedSection(archived)
                }
            }
            .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
        }
        .scrollIndicators(.never)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private func archivedSection(_ archived: [ServerProjectItem<ConversationModels>]) -> some View {
        VStack(spacing: SidebarMetrics.rowSpacing) {
            Button {
                showsArchived.toggle()
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(showsArchived ? 90 : 0))
                    Text(L("已归档 (\(archived.count))", "Archived (\(archived.count))"))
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
            .accessibilityLabel(L("已归档 (\(archived.count))", "Archived (\(archived.count))"))
            .accessibilityValue(showsArchived ? L("已展开", "Expanded") : L("已折叠", "Collapsed"))

            if showsArchived {
                ForEach(archived, id: \.id) { item in
                    let home = ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id)
                    SidebarProjectNode(
                        state: state,
                        item: item,
                        isExpanded: expandedArchivedKeys.contains(home.compositeKey),
                        isSelected: isProjectSelected(home),
                        onToggleExpand: {
                            if expandedArchivedKeys.contains(home.compositeKey) {
                                expandedArchivedKeys.remove(home.compositeKey)
                            } else {
                                expandedArchivedKeys.insert(home.compositeKey)
                            }
                        },
                        onOpenWindow: { onOpenProjectWindow(home) }
                    )
                }
            }
        }
        .padding(.top, DS.Spacing.sm)
    }

    /// 项目父行高亮：项目处于当前项目上下文且未选中具体会话（选中会话时只高亮会话子行）
    private func isProjectSelected(_ home: ProjectHomeRef) -> Bool {
        state.mainProjectHome?.compositeKey == home.compositeKey && state.selectedConversationRef == nil
    }
}

/// 侧栏项目节点：可折叠项目父行（折叠三角 + 项目图标 + 名称 + 未读 + 快捷按钮）与其下的会话子行
private struct SidebarProjectNode: View {
    @Bindable var state: AppState
    let item: ServerProjectItem<ConversationModels>
    let isExpanded: Bool
    let isSelected: Bool
    let onToggleExpand: () -> Void
    let onOpenWindow: () -> Void

    @State private var isProjectInfoPresented = false
    @State private var newThreadMenuAnchor = NativeMenuAnchorBox()
    @State private var pendingRenameThread: BotThread?
    @State private var renameThreadTitle = ""

    private var home: ProjectHomeRef {
        ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id)
    }

    private var data: ProjectListItemData { item.listItem }

    private var isProjectActive: Bool { item.project.status == .active }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        VStack(spacing: SidebarMetrics.rowSpacing) {
            projectRow
            if isExpanded {
                sessionRows
            }
        }
        .projectThreadRenameAlert(
            session: item.connection.session,
            pendingThread: $pendingRenameThread,
            title: $renameThreadTitle
        )
    }

    /// 项目父行：单击展开 / 折叠会话列表，双击打开项目独立两栏窗口
    private var projectRow: some View {
        HStack(spacing: 0) {
            Button {
                if NSApp.currentEvent?.clickCount == 2 {
                    onOpenWindow()
                } else {
                    onToggleExpand()
                }
            } label: {
                HStack(spacing: DS.Spacing.xs) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: DS.FontSize.md)
                    ProjectIcon(
                        name: data.project.name,
                        size: DS.Avatar.md,
                        hasWaitingConfirmation: data.hasWaitingConfirmation,
                        cornerRadius: DS.Radius.sm
                    )
                    Text(data.project.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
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

            trailingButtons
        }
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
        .nativeContextActions { contextMenu }
        .macSheet(isPresented: $isProjectInfoPresented, sizing: .form) { size in
            ProjectInfoSheet(
                session: item.connection.session,
                projectId: item.project.id,
                size: size,
                onClose: { isProjectInfoPresented = false },
                onOpenThread: { threadId in
                    state.openProjectInMain(
                        home,
                        conversationRef: ConversationRef(serverId: item.connection.id, conversationId: threadId)
                    )
                }
            )
        }
    }

    /// 右侧克制展示的快捷按钮：活跃项目「+」新建会话 + 项目信息
    private var trailingButtons: some View {
        HStack(spacing: DS.Spacing.xxs) {
            if isProjectActive {
                Button {
                    presentNewThread()
                } label: {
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
            Button {
                isProjectInfoPresented.toggle()
            } label: {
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
        .padding(.trailing, SidebarMetrics.rowHorizontalPadding)
    }

    private var helpText: String {
        var parts = [data.project.name, data.cleanSubtitle]
        if state.isMultiServer { parts.append(state.serverTitle(for: item.connection.id)) }
        return parts.joined(separator: " · ")
    }

    /// 项目行原生右键菜单：活跃项目含新建会话，全部项目含项目信息与在新窗口中打开
    private var contextMenu: MenuModel {
        var elements: [MenuElement] = []
        if isProjectActive {
            let members = projectMembers
            if let bot = ProjectNewThreadMenu.directBot(for: members) {
                elements.append(.action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                    openDraft(botId: bot.id)
                })
            } else {
                elements.append(.submenu(
                    title: L("新建会话", "New Session"),
                    icon: .systemImage("plus.bubble"),
                    elements: ProjectNewThreadMenu.elements(members: members) { bot in
                        openDraft(botId: bot.id)
                    }
                ))
            }
        }
        elements.append(.action(title: L("项目信息", "Project Info"), icon: .systemImage("info.circle")) {
            isProjectInfoPresented = true
        })
        elements.append(.action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
            onOpenWindow()
        })
        return MenuModel(elements: elements, remoteFiles: item.connection.session.remoteFiles)
    }

    /// 本项目当前成员（沿用项目成员既有排序，Lead 在首位）
    private var projectMembers: [ProjectMember] {
        item.connection.session.mirror.members(of: item.project.id)
    }

    /// 点项目行「+」：单成员直接开草稿，多成员在按钮下方弹出原生成员菜单
    private func presentNewThread() {
        let members = projectMembers
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            openDraft(botId: bot.id)
            return
        }
        NativeMenuPresenter.present(
            ProjectNewThreadMenu.model(members: members, remoteFiles: item.connection.session.remoteFiles) { bot in
                openDraft(botId: bot.id)
            },
            from: newThreadMenuAnchor,
            placement: .belowTrailing
        )
    }

    /// 为指定成员展开项目并开启懒创建草稿会话
    private func openDraft(botId: String) {
        state.expandProject(home)
        state.startProjectDraft(projectId: item.project.id, botId: botId, on: item.connection)
    }

    /// 项目下的会话子行：复用项目独立窗口同一行视图与右键菜单（草稿会话 + 开放会话），暂无会话时显示轻量单行
    @ViewBuilder
    private var sessionRows: some View {
        let rows = item.connection.session.mirror.projectWindowRows(projectId: item.project.id)
        if rows.isEmpty {
            Text(L("暂无会话", "No Sessions"))
                .font(.subheadline)
                .foregroundStyle(.tertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, SidebarMetrics.projectTreeIndent + SidebarMetrics.rowHorizontalPadding)
                .padding(.vertical, DS.Spacing.xs)
        } else {
            let selectedRef = state.selectedConversationRef
            VStack(spacing: SidebarMetrics.rowSpacing) {
                ForEach(rows) { row in
                    ProjectWindowThreadRow(
                        row: row,
                        isSelected: selectedRef == ConversationRef(serverId: item.connection.id, conversationId: row.id),
                        isProjectActive: isProjectActive,
                        leadingInset: SidebarMetrics.projectTreeIndent,
                        onSelect: {
                            state.selectConversation(ConversationRef(serverId: item.connection.id, conversationId: row.id))
                        },
                        menu: {
                            ProjectThreadRowMenu.model(
                                row: row,
                                isProjectActive: isProjectActive,
                                connection: item.connection,
                                state: state,
                                onRename: { thread in
                                    renameThreadTitle = thread.title
                                    pendingRenameThread = thread
                                }
                            )
                        }
                    )
                    .equatable()
                    .environment(\.remoteFiles, item.connection.session.remoteFiles)
                }
            }
        }
    }
}
