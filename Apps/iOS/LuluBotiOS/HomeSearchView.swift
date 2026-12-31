import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 首页搜索范围：各 Tab 只搜自己的内容
enum HomeSearchScope {
    /// 对话 Tab：搜会话消息
    case chats
    /// 项目 Tab：搜活跃项目
    case projects
    /// 制品 Tab：搜制品
    case artifacts

    /// 搜索框占位文案
    var placeholder: String {
        switch self {
        case .chats: L("搜索对话", "Search Chats")
        case .projects: L("搜索项目", "Search Projects")
        case .artifacts: L("搜索制品", "Search Artifacts")
        }
    }
}

/// 首页搜索结果：按所在 Tab 的范围搜索会话消息、活跃项目或制品，点击结果直接定位消息、进入项目或预览制品
struct HomeSearchView: View {
    let scope: HomeSearchScope
    @Bindable var state: MobileState
    @Bindable var filter: HomeFilterState
    @Bindable var search: HomeSearchModel<ConversationModels>
    let onSelectConversation: (ConversationRef) -> Void
    let onLocateMessage: (ConversationRef, TranscriptJumpTarget) -> Void
    let onOpenProject: (ServerConnection<ConversationModels>, String) -> Void
    let onOpenArtifact: (ArtifactEntry<ConversationModels>) -> Void

    private var connections: [ServerConnection<ConversationModels>] { state.connections }
    private var activeServerFilterId: String? { filter.activeServerId(in: connections) }

    var body: some View {
        let trimmedQuery = search.trimmedQuery
        let isSearchActive = search.isSearchActive
        let projects = scope == .projects ? search.matchedProjects : []
        let artifacts = scope == .artifacts ? search.matchedArtifacts : []
        let resultGroups = scope == .chats ? search.messageGroups : []
        let isAwaitingResults = scope == .chats && search.isAwaitingMessageResults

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
            if isSearchActive && projects.isEmpty && artifacts.isEmpty && resultGroups.isEmpty {
                if isAwaitingResults {
                    ProgressView()
                } else {
                    ContentUnavailableView.search(text: trimmedQuery)
                }
            }
        }
        .task(id: search.searchKey) {
            // 只有对话范围需要向服务端发起消息搜索
            guard scope == .chats else { return }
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
