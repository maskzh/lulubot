import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign

// MARK: - 项目：跨服列表与主区项目入口导航（Mac 侧栏项目会话树）

extension AppState {
    /// 跨服活跃项目列表（侧栏项目分区与菜单栏共用当前排序偏好）
    var activeProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.sortedActiveProjectItems(order: clientPreferences.projectSortOrder)
    }

    /// 切换项目列表排序方式并持久化到本地偏好
    func setProjectSortOrder(_ order: ProjectSortOrder) {
        guard clientPreferences.projectSortOrder != order else { return }
        var updated = clientPreferences
        updated.projectSortOrder = order
        updateClientPreferences(updated)
    }

    /// 跨服已归档项目只读列表（侧栏已归档分区用）
    var archivedProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.archivedProjectItems()
    }

    /// 主窗口主区当前有效目的地
    var mainDestination: MainDestination {
        mainNavigation.destination
    }

    /// 主窗口当前项目上下文（项目空态或项目内会话所属项目，已不存在时为 nil）
    var mainProjectHome: ProjectHomeRef? {
        guard let home = mainNavigation.activeProjectHome,
              let connection = pool.connection(for: home.serverId),
              connection.session.mirror.project(id: home.projectId) != nil else { return nil }
        return home
    }

    /// 项目在侧栏项目树中是否展开（用户手动切换过则以用户为准，否则有会话才默认展开）
    func isProjectExpanded(_ home: ProjectHomeRef) -> Bool {
        if let override = projectExpansionOverrides[home.compositeKey] { return override }
        guard let connection = pool.connection(for: home.serverId) else { return false }
        return !connection.session.mirror.projectWindowRows(projectId: home.projectId).isEmpty
    }

    /// 切换项目在侧栏项目树中的展开 / 折叠
    func toggleProjectExpanded(_ home: ProjectHomeRef) {
        projectExpansionOverrides[home.compositeKey] = !isProjectExpanded(home)
    }

    /// 确保项目在侧栏项目树中展开
    func expandProject(_ home: ProjectHomeRef) {
        projectExpansionOverrides[home.compositeKey] = true
    }

    /// 切到项目入口并展开该项目：有开放会话则选中指定会话（或首条会话），暂无会话则显示项目空态
    func openProjectInMain(_ home: ProjectHomeRef, conversationRef: ConversationRef? = nil) {
        guard let connection = pool.connection(for: home.serverId),
              connection.session.mirror.project(id: home.projectId) != nil else { return }
        expandProject(home)
        if let conversationRef,
           conversationRef.serverId == home.serverId,
           isConversationAvailable(conversationRef),
           connection.session.mirror.thread(id: conversationRef.conversationId)?.projectId == home.projectId {
            selectConversation(conversationRef)
            return
        }
        if let first = connection.session.mirror.projectHomeRows(projectId: home.projectId).first {
            selectConversation(ConversationRef(serverId: connection.id, conversationId: first.id))
            return
        }
        discardMainWindowDraftIfLeaving(mainNavigation.activeConversationRef, to: nil)
        mainNavigation.openProject(home)
        connection.session.toast = nil
        panelFocusRevision += 1
    }

    /// 左侧栏底部「制品」入口：主区切到跨服务器制品网格（对话与项目记忆位点保持不变）
    func openArtifacts() {
        mainNavigation.openArtifacts()
        panelFocusRevision += 1
    }

    /// 点击已归档项目：进入该项目只读会话（无开放会话时显示只读空态）
    func openArchivedProject(_ item: ServerProjectItem<ConversationModels>) {
        openProjectInMain(ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id))
    }

    /// 为项目开启懒创建草稿会话并在主窗口选中其聊天页（发出首条消息才真正创建会话）
    func startProjectDraft(projectId: String, botId: String? = nil, on connection: MacConnection? = nil) {
        let context = mainNavigation.activeProjectHome
        let target = connection ?? pool.connection(for: context?.serverId ?? "") ?? localConnection
        guard let draft = target.session.beginProjectDraft(projectId: projectId, botId: botId) else { return }
        selectConversation(ConversationRef(serverId: target.id, conversationId: draft.id))
    }

    /// 主窗口离开自己发起的未发送草稿时丢弃它（项目独立窗口持有的草稿绝不误删）
    func discardMainWindowDraftIfLeaving(_ previous: ConversationRef?, to next: ConversationRef?) {
        guard let previous, let connection = pool.connection(for: previous) else { return }
        let nextId = next?.serverId == previous.serverId ? next?.conversationId : nil
        connection.session.discardOwnedDraftOnLeave(
            from: previous.conversationId,
            to: nextId,
            ownedByOtherWindows: ownedProjectWindowDraftIds
        )
    }

    /// 项目内当前会话失效时顺延：优先同项目下一条开放会话，无则回到项目空态（绝不回退私聊）
    func advanceProjectConversationAfterUnavailable() {
        guard case .conversation(let ref, let home) = mainNavigation.projectsLocation else { return }
        let connection = pool.connection(for: home.serverId)
        guard connection?.session.mirror.project(id: home.projectId) != nil else {
            mainNavigation.removeProject(serverId: home.serverId, projectId: home.projectId)
            ensureProjectSelection()
            return
        }
        guard !isConversationAvailable(ref) else { return }
        let nextId = connection?.session.mirror.projectHomeRows(projectId: home.projectId).first?.id
        let next = nextId.map { ConversationRef(serverId: home.serverId, conversationId: $0) }
        mainNavigation.fallbackProjectConversation(to: next)
    }
}
