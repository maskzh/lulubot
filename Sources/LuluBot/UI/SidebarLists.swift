import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

// MARK: - 对话入口：跨服对话行单元格

/// 对话行单元格：只拿 state 与 ConversationRef，行内容在自身体内订阅镜像派生，单个 Bot 变化只重绘本行
struct SidebarConversationCell: View {
    let state: AppState
    let ref: ConversationRef
    let onOpenWindow: (ConversationRef) -> Void

    var body: some View {
        if let item = conversationItem {
            let data = item.listItem
            SidebarConversationRow(
                data: data,
                ref: item.ref,
                isSelected: state.selectedConversationRef == item.ref,
                showsServerName: state.isMultiServer,
                serverName: state.serverTitle(for: item.connection.id),
                help: help(for: item, data: data),
                onSelect: { state.selectConversation(item.ref) },
                onOpenWindow: { onOpenWindow(item.ref) }
            )
            .equatable()
            .environment(\.remoteFiles, item.connection.session.remoteFiles)
        } else {
            Color.clear
        }
    }

    private var conversationItem: ServerConversationItem<ConversationModels>? {
        guard let connection = state.pool.connection(for: ref.serverId),
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        return ServerConversationItem(ref: ref, connection: connection, target: target)
    }

    private func help(for item: ServerConversationItem<ConversationModels>, data: ConversationListItemData) -> String {
        var parts: [String] = [data.bot.name]
        if let summary = data.modelSummary {
            parts.append(summary.detailLabel)
        }
        if state.isMultiServer && item.connection.id != ServerIdentifier.local {
            parts.append(state.serverTitle(for: item.connection.id))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 制品入口：类型与服务器筛选导航

/// 侧栏制品筛选导航（短列表保持 SwiftUI）：类型分组绑定共享 ArtifactModel.selectedKind，多服时显示服务器分组
struct SidebarArtifactFilterList: View {
    @Bindable var state: AppState
    /// 顶部搜索框是否展开：决定列表顶部悬浮控件留白高度
    let showsSearch: Bool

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
            .padding(.top, SidebarMetrics.listContentTopInset(showsSearch: showsSearch))
            .padding(.bottom, DS.Spacing.md)
        }
        .scrollIndicators(.never)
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

// MARK: - 全局搜索结果：项目 / 制品 / 对话消息行单元格

/// 搜索结果分组标题（项目 / 制品），语言切换时实时刷新文案
enum SidebarSearchSectionKind: Equatable {
    /// 项目分组
    case projects
    /// 制品分组
    case artifacts

    /// 当前语言下的分组标题
    @MainActor
    var title: String {
        switch self {
        case .projects: return L("项目", "Projects")
        case .artifacts: return L("制品", "Artifacts")
        }
    }
}

/// 搜索结果分组标题视图（纯展示，供单元格与行高测量共用）
struct SidebarSearchSectionHeader: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.top, SidebarMetrics.searchGroupGap)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 搜索结果分组标题单元格
struct SidebarSearchSectionHeaderCell: View {
    let state: AppState
    let kind: SidebarSearchSectionKind

    var body: some View {
        let _ = state.clientPreferences.language
        SidebarSearchSectionHeader(title: kind.title)
    }
}

/// 搜索结果命中项目行单元格
struct SidebarSearchProjectCell: View {
    let state: AppState
    let home: ProjectHomeRef

    var body: some View {
        if let connection = state.pool.connection(for: home.serverId),
           let project = connection.session.mirror.project(id: home.projectId),
           let overview = connection.session.mirror.projectOverview(projectId: home.projectId) {
            let item = ServerProjectItem(connection: connection, project: project, overview: overview)
            SidebarProjectRow(
                data: item.listItem,
                isSelected: false,
                showsServerName: state.isMultiServer,
                serverName: state.serverTitle(for: connection.id),
                onSelect: {
                    state.openProjectInMain(home)
                }
            )
            .equatable()
        } else {
            Color.clear
        }
    }
}

/// 搜索结果命中制品行单元格
struct SidebarSearchArtifactCell: View {
    let state: AppState
    let serverId: String
    let artifactId: String

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        if let entry = state.homeSearch.matchedArtifacts.first(where: { $0.serverId == serverId && $0.id == artifactId }) {
            Button {
                MacArtifactOpener.open(entry) { message in
                    entry.connection.session.toast = message
                }
            } label: {
                ArtifactSearchRow(
                    entry: entry,
                    showsServerName: state.isMultiServer && state.activeServerFilterId == nil
                )
                .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                .padding(.vertical, SidebarMetrics.rowVerticalPadding)
            }
            .buttonStyle(.plain)
            .hoverSidebarRow(in: shape, isSelected: false)
        } else {
            Color.clear
        }
    }
}

/// 搜索结果消息命中分组头单元格
struct SidebarSearchMessageGroupCell: View {
    let state: AppState
    let ref: ConversationRef

    var body: some View {
        if let group = state.homeSearch.messageGroups.first(where: { $0.ref == ref }) {
            SearchResultGroupHeader(group: group)
                .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
                .padding(.top, SidebarMetrics.searchGroupGap)
        } else {
            Color.clear
        }
    }
}

/// 搜索结果消息命中行单元格
struct SidebarSearchMessageHitCell: View {
    let state: AppState
    let ref: ConversationRef
    let hitId: String

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    var body: some View {
        if let group = state.homeSearch.messageGroups.first(where: { $0.ref == ref }),
           let hit = group.hits.first(where: { $0.id == hitId }) {
            let canOpen = state.pool.connection(for: group.ref)?.session.mirror.target(for: group.ref.conversationId) != nil
            let query = state.homeSearch.trimmedQuery
            Button {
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
        } else {
            Color.clear
        }
    }
}

/// 搜索结果等待消息结果时的尾部加载行
struct SidebarSearchLoadingCell: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .padding(.vertical, DS.Spacing.sm)
    }
}

/// 搜索结果空态与等待中遮罩：同时负责按搜索词触发消息搜索
struct SidebarSearchOverlay: View {
    let state: AppState

    var body: some View {
        let search = state.homeSearch
        let query = search.trimmedQuery
        let projects = search.matchedProjects
        let artifacts = search.matchedArtifacts
        let groups = search.messageGroups
        ZStack {
            if projects.isEmpty && artifacts.isEmpty && groups.isEmpty {
                if search.isAwaitingMessageResults {
                    ProgressView()
                        .controlSize(.small)
                } else if !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .task(id: search.searchKey) {
            await search.update()
        }
    }
}

/// 对话 / 项目列表空态提示遮罩
struct SidebarListEmptyOverlay: View {
    let state: AppState
    let mode: SidebarListMode

    /// 当前全部连接是否已完成首份快照加载（避免连接尚未就绪时误报「还没有 Bot/项目」）
    private var allSnapshotsLoaded: Bool {
        let connections = state.sortedConnections
        return !connections.isEmpty && connections.allSatisfy { $0.session.mirror.hasLoadedSnapshot }
    }

    var body: some View {
        Group {
            switch mode {
            case .conversations:
                if state.filteredConversationItems.isEmpty {
                    if state.activeServerFilterId != nil {
                        SidebarEmptyHint(
                            symbol: "line.3.horizontal.decrease.circle",
                            title: L("暂无对话", "No Chats"),
                            message: L("切换筛选查看其他服务端", "Switch filter to view other servers")
                        )
                    } else if allSnapshotsLoaded {
                        SidebarEmptyHint(
                            symbol: "person.crop.circle.badge.plus",
                            title: L("还没有 Bot", "No Bots Yet"),
                            message: L("点右上角 + 新建一个 Bot", "Click + at the top to create a Bot")
                        )
                    }
                }
            case .projects:
                if state.filteredActiveProjectItems.isEmpty && state.filteredArchivedProjectItems.isEmpty {
                    if state.activeServerFilterId != nil {
                        SidebarEmptyHint(
                            symbol: "line.3.horizontal.decrease.circle",
                            title: L("暂无项目", "No Projects"),
                            message: L("切换筛选查看其他服务端", "Switch filter to view other servers")
                        )
                    } else if allSnapshotsLoaded {
                        SidebarEmptyHint(
                            symbol: "folder.badge.plus",
                            title: L("还没有项目", "No Projects Yet"),
                            message: L("点右上角 + 新建一个项目", "Click + at the top to create a project")
                        )
                    }
                }
            case .projectWindow, .search:
                EmptyView()
            }
        }
        .allowsHitTesting(false)
    }
}
