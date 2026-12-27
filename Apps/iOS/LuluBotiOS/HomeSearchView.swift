import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 搜索 Tab 共享查询状态：原生 UISearchController 与 SwiftUI 结果列表双向绑定
@MainActor
@Observable
final class HomeSearchState {
    var query: String

    init() {
        self.query = Self.debugInitialQuery
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_SEARCH_QUERY 指定初始搜索词（截图验收用）
    private static var debugInitialQuery: String {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SEARCH_QUERY"] ?? ""
        #else
        ""
        #endif
    }
}

/// 首页搜索 Tab：对活跃项目与会话消息统一搜索，点击结果直接进入项目或定位消息
struct HomeSearchView: View {
    @Bindable var state: MobileState
    let searchState: HomeSearchState
    @Bindable var filter: HomeFilterState
    let onSelectConversation: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onOpenArtifact: (ArtifactEntry) -> Void

    @State private var messageSearch = ConversationSearchModel<ConversationModels>()

    /// 搜索框占位文案
    static let placeholder = L("搜索会话、项目与制品", "Search Conversations, Projects & Artifacts")

    private var connections: [ServerConnection<ConversationModels>] { state.connections }

    /// 实际生效的服务器筛选：所选服务器已不在连接中时回退到全部
    private var activeServerFilterId: String? {
        guard let selectedServerId = filter.selectedServerId,
              connections.contains(where: { $0.id == selectedServerId }) else { return nil }
        return selectedServerId
    }

    /// 参与搜索的连接：沿用首页共享的服务器筛选
    private var filteredConnections: [ServerConnection<ConversationModels>] {
        guard let serverId = activeServerFilterId else { return connections }
        return connections.filter { $0.id == serverId }
    }

    var body: some View {
        let query = searchState.query
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isSearchActive = !trimmedQuery.isEmpty
        let projects = isSearchActive ? matchedProjects(trimmedQuery) : []
        let artifacts = isSearchActive ? matchedArtifacts(trimmedQuery) : []
        let resultGroups = messageSearch.resultsQuery == trimmedQuery ? messageSearch.groups : []
        let isAwaitingResults = isSearchActive
            && (messageSearch.isSearching || messageSearch.resultsQuery != trimmedQuery)

        List {
            if isSearchActive {
                if !projects.isEmpty {
                    Section {
                        ForEach(projects, id: \.id) { item in
                            projectRow(item)
                        }
                    } header: {
                        Text(L("项目", "Projects"))
                            .textCase(nil)
                    }
                }
                if !artifacts.isEmpty {
                    Section {
                        ForEach(artifacts) { item in
                            artifactRow(item)
                        }
                    } header: {
                        Text(L("制品", "Artifacts"))
                            .textCase(nil)
                    }
                }
                ForEach(resultGroups) { group in
                    Section {
                        ForEach(group.hits) { hit in
                            hitRow(group, hit, query: trimmedQuery)
                        }
                    } header: {
                        SearchResultGroupHeader(group: group)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollContentBackground(.hidden)
        .background(DS.Surface.pageBackground)
        .scrollDismissesKeyboard(.interactively)
        .overlay {
            if !isSearchActive {
                ContentUnavailableView(
                    L("搜索", "Search"),
                    systemImage: "magnifyingglass",
                    description: Text(L("搜索会话消息、项目与制品", "Search conversations, messages, projects and artifacts"))
                )
            } else if projects.isEmpty && artifacts.isEmpty && resultGroups.isEmpty {
                if isAwaitingResults {
                    ProgressView()
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
        }
        .task(id: searchTaskKey(query: trimmedQuery)) {
            await messageSearch.update(query: query, connections: filteredConnections)
        }
    }

    /// 搜索任务标识：查询词、服务器筛选或连接变化时重新发起搜索
    private func searchTaskKey(query: String) -> String {
        "\(query)|\(filter.selectedServerId ?? "all")|\(filteredConnections.map(\.id).joined(separator: ","))"
    }

    /// 按标题、ID、描述、Bot 与服务器名匹配所选服务器范围内的制品（按 serverId + artifactId 唯一标识）
    private func matchedArtifacts(_ trimmedQuery: String) -> [ArtifactEntry] {
        let model = ArtifactModel(pool: state.pool, selectedServerId: activeServerFilterId)
        model.searchText = trimmedQuery
        return model.searchMatchedEntries
    }

    /// 按名称匹配所选服务器范围内的活跃项目
    private func matchedProjects(_ trimmedQuery: String) -> [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return state.pool.activeProjectItems().filter { item in
            visibleIds.contains(item.connection.id)
                && item.project.name.localizedCaseInsensitiveContains(trimmedQuery)
        }
    }

    private func projectRow(_ item: ServerProjectItem<ConversationModels>) -> some View {
        Button {
            onOpenProject(item.connection, item.project.id)
        } label: {
            ProjectListRow(
                project: item.project,
                subtitle: ProjectSubtitle.forOverview(item.overview),
                secondarySubtitle: ProjectSubtitle.secondaryForOverview(item.overview),
                unreadCount: item.overview.unreadCount,
                isBusy: item.overview.isBusy,
                hasWaitingConfirmation: item.overview.hasWaitingConfirmation
            )
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .listRowBackground(DS.Surface.pageBackground)
    }

    /// 制品搜索结果行：类型图标 + 标题 + 类型 / Bot / 服务器摘要，点击按 kind 预览
    private func artifactRow(_ entry: ArtifactEntry) -> some View {
        let presentation = ArtifactPresentation(kind: entry.meta.kind)
        let subtitleParts: [String] = [
            presentation.kindLabel,
            entry.meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines),
            connections.count >= 2 ? entry.serverName : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return Button {
            onOpenArtifact(entry)
        } label: {
            HStack(spacing: DS.Spacing.md) {
                Image(systemName: presentation.symbolName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(BrandTheme.accent)
                    .frame(width: DS.Avatar.md, height: DS.Avatar.md)
                    .background(DS.Surface.artifactCoverFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(entry.meta.title.isEmpty ? entry.meta.id : entry.meta.title)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitleParts.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .listRowBackground(DS.Surface.pageBackground)
    }

    private func hitRow(_ group: MessageSearchGroup, _ hit: SearchMessageHit, query: String) -> some View {
        let canOpen = state.pool.connection(for: group.ref)?.session.mirror.target(for: group.ref.conversationId) != nil
        return Button {
            guard canOpen else { return }
            onLocateMessage(group.ref, hit.jumpTarget)
        } label: {
            MessageSearchHitRow(hit: hit, conversationName: group.name, query: query, isClosed: !canOpen)
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(!canOpen)
        .listRowBackground(DS.Surface.pageBackground)
    }

}
