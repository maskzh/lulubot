import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign

/// 跨会话消息定位请求（全局搜索命中点击后由 AppState 发出，对话区消费）
struct TranscriptJumpRequest: Equatable {
    /// 请求唯一标识：连续点击同一目标也能重新触发定位
    let id: UUID
    /// 目标会话跨服引用
    let ref: ConversationRef
    /// 目标消息跳转位置
    let target: TranscriptJumpTarget
}

// MARK: - 三入口切换、共享服务器筛选与全局搜索跳转

extension AppState {
    /// 按当前服务器筛选参与展示的连接
    var filteredConnections: [MacConnection] {
        homeFilter.filteredConnections(from: sortedConnections)
    }

    /// 当前生效的服务器筛选 id（筛选失效时为 nil）
    var activeServerFilterId: String? {
        homeFilter.activeServerId(in: sortedConnections)
    }

    /// 受服务器筛选、状态筛选与排序偏好约束的跨服对话列表（置顶优先）
    var filteredConversationItems: [ServerConversationItem<ConversationModels>] {
        homeFilter.activeConversationItems(
            in: pool,
            order: clientPreferences.conversationSortOrder,
            filter: clientPreferences.conversationFilter
        )
    }

    /// 受服务器筛选约束的活跃项目列表（与 iOS 共用 HomeFilterState + 统一排序）
    var filteredActiveProjectItems: [ServerProjectItem<ConversationModels>] {
        homeFilter.activeProjectItems(
            in: pool,
            order: clientPreferences.projectSortOrder,
            filter: clientPreferences.projectFilter
        )
    }

    /// 受服务器筛选约束的已归档项目列表
    var filteredArchivedProjectItems: [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return pool.archivedProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    /// 按当前服务器筛选统计指定一级入口的未读总数（仅对话与项目计入，制品恒为 0）
    func sectionUnreadCount(for section: MainSection) -> Int {
        switch section {
        case .chats:
            return homeFilter.chatUnreadCount(in: sortedConnections)
        case .projects:
            return homeFilter.projectUnreadCount(in: sortedConnections)
        case .artifacts:
            return 0
        }
    }

    /// 切换主窗口一级入口：项目入口无有效项目时自动选中首个活跃项目
    func selectSection(_ section: MainSection) {
        mainNavigation.selectSection(section)
        if section == .projects {
            ensureProjectSelection()
        }
    }

    /// 项目入口：无项目位点时自动选中首个活跃项目；项目已不存在时清理并顺延；项目内失效会话顺延同项目会话或回到项目空态
    func ensureProjectSelection() {
        guard mainNavigation.section == .projects else { return }
        let projectExists: (ProjectHomeRef) -> Bool = { home in
            self.pool.connection(for: home.serverId)?.session.mirror.project(id: home.projectId) != nil
        }
        switch mainNavigation.projectsLocation {
        case .empty:
            guard let first = filteredActiveProjectItems.first else { return }
            openProjectInMain(ProjectHomeRef(serverId: first.connection.id, projectId: first.project.id))
        case .project(let home):
            guard !projectExists(home) else { return }
            mainNavigation.removeProject(serverId: home.serverId, projectId: home.projectId)
            ensureProjectSelection()
        case .conversation(let ref, let home):
            guard projectExists(home) else {
                mainNavigation.removeProject(serverId: home.serverId, projectId: home.projectId)
                ensureProjectSelection()
                return
            }
            guard !isConversationAvailable(ref) else { return }
            advanceProjectConversationAfterUnavailable()
        }
    }

    /// 更新共享服务器筛选：同步制品模型使用的服务器范围
    func setServerFilter(_ serverId: String?) {
        homeFilter.selectedServerId = serverId
        syncArtifactServerFilter()
    }

    /// 连接列表变化后清理失效筛选，并同步制品模型
    func reconcileServerFilter() {
        homeFilter.reconcile(with: sortedConnections)
        syncArtifactServerFilter()
    }

    /// 把生效的服务器筛选同步到共享制品模型
    func syncArtifactServerFilter() {
        artifactModel.selectedServerId = homeFilter.activeServerId(in: sortedConnections)
    }

    /// 切换制品列表排序方式并持久化到本地偏好
    func setArtifactSortOrder(_ order: ArtifactSortOrder) {
        guard clientPreferences.artifactSortOrder != order else { return }
        var updated = clientPreferences
        updated.artifactSortOrder = order
        updateClientPreferences(updated)
        artifactModel.sortOrder = order
    }

    /// 从全局搜索命中打开会话消息：切换会话并发出定位请求
    func locateMessage(in ref: ConversationRef, target: TranscriptJumpTarget) {
        selectConversation(ref)
        pendingMessageJump = TranscriptJumpRequest(id: UUID(), ref: ref, target: target)
    }

    /// 对话区消费一条消息定位请求
    func consumePendingMessageJump(id: UUID) {
        guard pendingMessageJump?.id == id else { return }
        pendingMessageJump = nil
    }
}
