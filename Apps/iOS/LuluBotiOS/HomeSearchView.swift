import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 首页搜索 Tab：对活跃项目、制品与会话消息统一搜索，点击结果直接进入项目、制品或定位消息
struct HomeSearchView: View {
    @Bindable var state: MobileState
    @Bindable var filter: HomeFilterState
    @Bindable var search: HomeSearchModel<ConversationModels>
    let onSelectConversation: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onOpenArtifact: (ArtifactEntry<ConversationModels>) -> Void

    /// 搜索框占位文案
    static let placeholder = L("搜索对话、项目与制品", "Search Chats, Projects & Artifacts")

    private var connections: [ServerConnection<ConversationModels>] { state.connections }
    private var activeServerFilterId: String? { filter.activeServerId(in: connections) }

    var body: some View {
        let trimmedQuery = search.trimmedQuery
        let isSearchActive = search.isSearchActive
        let projects = search.matchedProjects
        let artifacts = search.matchedArtifacts
        let resultGroups = search.messageGroups
        let isAwaitingResults = search.isAwaitingMessageResults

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
                if isAwaitingResults && (!projects.isEmpty || !artifacts.isEmpty || !resultGroups.isEmpty) {
                    HStack {
                        Spacer(minLength: 0)
                        ProgressView()
                        Spacer(minLength: 0)
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(DS.Surface.pageBackground)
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
                let descriptionText: String = if let activeServerFilterId {
                    L(
                        "在「\(state.serverTitle(for: activeServerFilterId))」中搜索对话消息、项目与制品",
                        "Search chats, messages, projects and artifacts in \(state.serverTitle(for: activeServerFilterId))"
                    )
                } else {
                    L("搜索对话消息、项目与制品", "Search chats, messages, projects and artifacts")
                }
                ContentUnavailableView(
                    L("搜索", "Search"),
                    systemImage: "magnifyingglass",
                    description: Text(descriptionText)
                )
            } else if projects.isEmpty && artifacts.isEmpty && resultGroups.isEmpty {
                if isAwaitingResults {
                    ProgressView()
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
        }
        .task(id: search.searchKey) {
            await search.update()
        }
    }

    private func projectRow(_ item: ServerProjectItem<ConversationModels>) -> some View {
        let row = item.listItem
        return Button {
            onOpenProject(item.connection, item.project.id)
        } label: {
            ProjectListRow(
                project: row.project,
                subtitle: row.cleanSubtitle,
                date: row.latestActivity,
                unreadCount: row.unreadCount,
                hasWaitingConfirmation: row.hasWaitingConfirmation
            )
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .environment(\.remoteFiles, item.connection.session.remoteFiles)
        .listRowBackground(DS.Surface.pageBackground)
    }

    /// 制品搜索结果行：复用共享 ArtifactSearchRow，点击按 kind 预览
    private func artifactRow(_ entry: ArtifactEntry<ConversationModels>) -> some View {
        Button {
            onOpenArtifact(entry)
        } label: {
            ArtifactSearchRow(
                entry: entry,
                showsServerName: connections.count >= 2 && activeServerFilterId == nil
            )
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
