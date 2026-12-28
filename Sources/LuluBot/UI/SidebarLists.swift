import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 对话入口：跨服对话列表

/// 侧栏对话列表：受共享服务器筛选约束的跨服对话（置顶优先 + 最近活跃倒序）
struct SidebarConversationList: View {
    @Bindable var state: AppState
    let onOpenWindow: (ConversationRef) -> Void
    let onRequestDelete: (Bot, ConversationRef, MacConnection) -> Void

    var body: some View {
        let items = state.filteredConversationItems
        let selectedRef = state.selectedConversationRef
        if items.isEmpty {
            emptyHint
        } else {
            ScrollView {
                LazyVStack(spacing: SidebarMetrics.rowSpacing) {
                    ForEach(items, id: \.ref) { item in
                        row(item, selectedRef: selectedRef)
                    }
                }
                .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
                .padding(.vertical, DS.Spacing.sm)
            }
            .scrollIndicators(.never)
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
    }

    private var emptyHint: some View {
        Group {
            if state.activeServerFilterId != nil {
                SidebarEmptyHint(
                    symbol: "line.3.horizontal.decrease.circle",
                    title: L("暂无对话", "No Chats"),
                    message: L("切换筛选查看其他服务端", "Switch filter to view other servers")
                )
            } else {
                SidebarEmptyHint(
                    symbol: "person.crop.circle.badge.plus",
                    title: L("还没有 Bot", "No Bots Yet"),
                    message: L("点右上角 + 新建一个 Bot", "Click + at the top to create a Bot")
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func row(_ item: ServerConversationItem<ConversationModels>, selectedRef: ConversationRef?) -> some View {
        let data = item.listItem
        let isSelected = selectedRef == item.ref
        return SidebarConversationRow(
            data: data,
            ref: item.ref,
            isSelected: isSelected,
            showsServerName: state.isMultiServer,
            serverName: state.serverTitle(for: item.connection.id),
            help: shortcutHelp(for: item, data: data),
            onSelect: { state.selectConversation(item.ref) },
            onOpenWindow: { onOpenWindow(item.ref) },
            menu: { menuModel(for: item, selectedRef: selectedRef) }
        )
        .equatable()
        .environment(\.remoteFiles, item.connection.session.remoteFiles)
    }

    private func shortcutHelp(for item: ServerConversationItem<ConversationModels>, data: ConversationListItemData) -> String {
        var parts: [String] = [data.bot.name]
        if let summary = data.modelSummary {
            parts.append(summary.detailLabel)
        }
        if state.isMultiServer && item.connection.id != ServerIdentifier.local {
            parts.append(state.serverTitle(for: item.connection.id))
        }
        return parts.joined(separator: " · ")
    }

    /// 对话行右键菜单：新窗口、置顶 / 取消置顶、新建会话、标已读 / 未读、删除 Bot
    private func menuModel(
        for item: ServerConversationItem<ConversationModels>,
        selectedRef: ConversationRef?
    ) -> MenuModel {
        let bot = item.target.bot
        let mirror = item.connection.session.mirror
        let pinned = mirror.isPinned(bot.id)
        // 私聊入口只承接同 Bot 的私聊会话，不把项目会话带入新会话
        let currentThreadId: String? = if let ref = selectedRef,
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
            .action(title: L("新建会话", "New Session"), icon: .systemImage("plus.bubble")) {
                state.startNewThread(for: bot, from: currentThreadId ?? bot.id, on: item.connection)
            },
        ]
        if mirror.unreadCount(forBot: bot) > 0 {
            elements.append(.action(title: L("标为已读", "Mark as Read"), icon: .systemImage("envelope.open")) {
                for thread in mirror.openThreads(for: bot.id) {
                    item.connection.session.markRead(conversationId: thread.id)
                }
            })
        } else if !mirror.tasks(for: bot.id).isEmpty {
            elements.append(.action(title: L("标为未读", "Mark as Unread"), icon: .systemImage("envelope.badge")) {
                item.connection.session.markUnread(conversationId: bot.id)
            })
        }
        if !bot.isLead {
            elements.append(.separator)
            elements.append(.action(title: L("删除 Bot", "Delete Bot"), icon: .systemImage("trash"), role: .destructive) {
                onRequestDelete(bot, item.ref, item.connection)
            })
        }
        return MenuModel(elements: elements)
    }
}

// MARK: - 项目入口：活跃项目 + 可折叠已归档分区

/// 侧栏项目列表：受共享服务器筛选约束的活跃项目，底部附可折叠的已归档分区
struct SidebarProjectList: View {
    @Bindable var state: AppState
    /// 双击项目行 / 右键「在新窗口中打开」的项目独立窗口入口
    let onOpenProjectWindow: (ProjectHomeRef) -> Void

    /// 已归档分区是否展开
    @State private var showsArchived = false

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
                    activeRow(item)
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

    private func activeRow(_ item: ServerProjectItem<ConversationModels>) -> some View {
        let home = state.mainProjectHome
        let isSelected = home?.serverId == item.connection.id && home?.projectId == item.project.id
        return SidebarProjectRow(
            data: item.listItem,
            isSelected: isSelected,
            showsServerName: state.isMultiServer,
            serverName: state.serverTitle(for: item.connection.id),
            onSelect: { state.openProjectHome(item.project.id, on: item.connection) },
            onOpenWindow: {
                onOpenProjectWindow(ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id))
            }
        )
        .equatable()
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
                    SidebarArchivedProjectRow(
                        data: item.listItem,
                        serverName: state.serverTitle(for: item.connection.id),
                        onOpenWindow: {
                            onOpenProjectWindow(ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id))
                        },
                        onSelect: { state.openArchivedProject(item) }
                    )
                }
            }
        }
        .padding(.top, DS.Spacing.sm)
    }
}

// MARK: - 制品入口：类型与服务器筛选导航

/// 侧栏制品筛选导航（布局零跳动）：类型分组绑定共享 ArtifactModel.selectedKind，多服时显示服务器分组
struct SidebarArtifactFilterList: View {
    @Bindable var state: AppState

    var body: some View {
        let model = state.artifactModel
        let activeServerId = state.activeServerFilterId
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xl) {
                section(title: L("类型", "Type")) {
                    ForEach(ArtifactKindFilter.allCases) { option in
                        SidebarFilterRow(
                            icon: option.symbolName,
                            title: option.title,
                            count: model.count(for: option),
                            isSelected: model.selectedKind == option
                        ) {
                            model.selectedKind = option
                        }
                    }
                }
                if state.isMultiServer {
                    section(title: L("服务器", "Server")) {
                        SidebarFilterRow(
                            icon: ServerIcon.cloud.symbolName,
                            title: L("全部", "All"),
                            count: nil,
                            isSelected: activeServerId == nil
                        ) {
                            state.setServerFilter(nil)
                        }
                        ForEach(state.sortedConnections, id: \.id) { connection in
                            SidebarFilterRow(
                                icon: state.serverIcon(for: connection.id).symbolName,
                                title: state.serverTitle(for: connection.id),
                                count: nil,
                                isSelected: activeServerId == connection.id
                            ) {
                                state.setServerFilter(connection.id)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
            .padding(.vertical, DS.Spacing.md)
        }
        .scrollIndicators(.never)
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    @ViewBuilder
    private func section<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                .padding(.bottom, DS.Spacing.xxs)
            content()
        }
    }
}

// MARK: - 全局搜索结果：项目 / 制品 / 对话消息

/// 侧栏全局搜索结果：输入非空查询词时替代三入口列表，展示项目、制品与对话消息三组结果
struct SidebarSearchResults: View {
    @Bindable var state: AppState

    var body: some View {
        let search = state.homeSearch
        let query = search.trimmedQuery
        let projects = search.matchedProjects
        let artifacts = search.matchedArtifacts
        let groups = search.messageGroups
        let awaiting = search.isAwaitingMessageResults
        ScrollView {
            LazyVStack(alignment: .leading, spacing: DS.Spacing.xl) {
                if !projects.isEmpty {
                    VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
                        groupHeader(L("项目", "Projects"))
                        ForEach(projects, id: \.id) { item in
                            projectRow(item)
                        }
                    }
                }
                if !artifacts.isEmpty {
                    VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
                        groupHeader(L("制品", "Artifacts"))
                        ForEach(artifacts) { entry in
                            artifactRow(entry)
                        }
                    }
                }
                ForEach(groups) { group in
                    VStack(alignment: .leading, spacing: SidebarMetrics.rowSpacing) {
                        SearchResultGroupHeader(group: group)
                            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                        ForEach(group.hits) { hit in
                            hitRow(group, hit, query: query)
                        }
                    }
                }
                if awaiting && (!projects.isEmpty || !artifacts.isEmpty || !groups.isEmpty) {
                    ProgressView()
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, DS.Spacing.sm)
                }
            }
            .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
        }
        .scrollIndicators(.never)
        .scrollEdgeEffectStyle(.soft, for: .all)
        .overlay {
            if projects.isEmpty && artifacts.isEmpty && groups.isEmpty {
                if awaiting {
                    ProgressView()
                        .controlSize(.small)
                } else if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .task(id: search.searchKey) {
            await search.update()
        }
    }

    private func groupHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
    }

    private func projectRow(_ item: ServerProjectItem<ConversationModels>) -> some View {
        SidebarProjectRow(
            data: item.listItem,
            isSelected: false,
            showsServerName: state.isMultiServer,
            serverName: state.serverTitle(for: item.connection.id),
            onSelect: { state.openProjectHome(item.project.id, on: item.connection) },
            onOpenWindow: nil
        )
        .equatable()
    }

    private func artifactRow(_ entry: ArtifactEntry<ConversationModels>) -> some View {
        Button {
            MacArtifactOpener.open(entry) { message in
                entry.connection.session.toast = message
            }
        } label: {
            SidebarArtifactRow(entry: entry, showsServerName: state.isMultiServer)
        }
        .buttonStyle(.plain)
        .hoverSidebarRow(
            in: RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous),
            isSelected: false
        )
    }

    private func hitRow(_ group: MessageSearchGroup, _ hit: SearchMessageHit, query: String) -> some View {
        let canOpen = state.pool.connection(for: group.ref)?.session.mirror.target(for: group.ref.conversationId) != nil
        let shape = RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
        return Button {
            guard canOpen else { return }
            state.locateMessage(in: group.ref, target: hit.jumpTarget)
        } label: {
            MessageSearchHitRow(hit: hit, conversationName: group.name, query: query, isClosed: !canOpen)
                .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                .padding(.vertical, DS.Spacing.xxs)
        }
        .buttonStyle(.plain)
        .disabled(!canOpen)
        .hoverSidebarRow(in: shape, isSelected: false)
    }
}
