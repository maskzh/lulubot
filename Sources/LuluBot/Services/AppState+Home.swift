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

    /// 受服务器筛选约束的跨服对话列表（置顶优先 + 最近活跃倒序）
    var filteredConversationItems: [ServerConversationItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return sortedConversationItems.filter { visibleIds.contains($0.connection.id) }
    }

    /// 受服务器筛选约束的活跃项目列表
    var filteredActiveProjectItems: [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return pool.activeProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    /// 受服务器筛选约束的已归档项目列表
    var filteredArchivedProjectItems: [ServerProjectItem<ConversationModels>] {
        let visibleIds = Set(filteredConnections.map(\.id))
        return pool.archivedProjectItems().filter { visibleIds.contains($0.connection.id) }
    }

    /// 切换主窗口一级入口：项目入口无有效项目时自动选中首个活跃项目
    func selectSection(_ section: MainSection) {
        mainNavigation.selectSection(section)
        if section == .projects {
            ensureProjectSelection()
        }
    }

    /// 项目入口且当前没有有效项目时：有活跃项目自动选中首项进入项目主页，否则保持空态
    func ensureProjectSelection() {
        guard mainNavigation.section == .projects else { return }
        if let home = mainNavigation.activeProjectHome {
            if pool.connection(for: home.serverId)?.session.mirror.project(id: home.projectId) != nil {
                // 项目内会话在后台被关闭 / 删除时退回项目主页，绝不回退到私聊列表
                mainNavigation.fallbackUnavailableProjectConversation(isAvailable: isConversationAvailable)
                return
            }
            mainNavigation.removeProject(serverId: home.serverId, projectId: home.projectId)
        }
        guard let first = filteredActiveProjectItems.first else { return }
        mainNavigation.openProjectHome(ProjectHomeRef(serverId: first.connection.id, projectId: first.project.id))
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
