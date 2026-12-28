import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign

// MARK: - 项目：跨服列表与主区项目主页导航

extension AppState {
    /// 跨服活跃项目列表（侧栏项目分区用）
    var activeProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.activeProjectItems()
    }

    /// 跨服已归档项目只读列表（侧栏底部 popover 用）
    var archivedProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.archivedProjectItems()
    }

    /// 主窗口主区当前有效目的地（项目已不存在时退回项目入口空态）
    var mainDestination: MainDestination {
        switch mainNavigation.destination {
        case .conversation:
            return .conversation
        case .artifacts:
            return .artifacts
        case .projectsEmpty:
            return .projectsEmpty
        case .projectHome(let home):
            guard let connection = pool.connection(for: home.serverId),
                  connection.session.mirror.project(id: home.projectId) != nil else { return .projectsEmpty }
            return .projectHome(home)
        }
    }

    /// 主窗口当前项目上下文（项目主页或项目内会话所属主页，已不存在时为 nil）
    var mainProjectHome: ProjectHomeRef? {
        guard let home = mainNavigation.activeProjectHome,
              let connection = pool.connection(for: home.serverId),
              connection.session.mirror.project(id: home.projectId) != nil else { return nil }
        return home
    }

    /// 当前选中会话所属项目；停留在项目主页时取项目主页上下文（侧栏项目项高亮用）
    func selectedProject(on connection: MacConnection) -> Project? {
        if let home = mainProjectHome, home.serverId == connection.id {
            return connection.session.mirror.project(id: home.projectId)
        }
        guard let ref = selectedConversationRef, ref.serverId == connection.id,
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        return connection.session.mirror.project(for: target.thread)
    }

    /// 点击侧栏项目图标：主区切到该项目主页（对话入口与其他入口记忆位点保持不变）
    func openProjectHome(_ projectId: String, on connection: MacConnection) {
        guard connection.session.mirror.project(id: projectId) != nil else { return }
        mainNavigation.openProjectHome(ProjectHomeRef(serverId: connection.id, projectId: projectId))
        pool.connection(for: connection.id)?.session.toast = nil
        panelFocusRevision += 1
    }

    /// 左侧栏底部「制品」入口：主区切到跨服务器制品网格（对话与项目记忆位点保持不变）
    func openArtifacts() {
        mainNavigation.openArtifacts()
        panelFocusRevision += 1
    }

    /// 点击已归档项目：同样进入项目主页只读态
    func openArchivedProject(_ item: ServerProjectItem<ConversationModels>) {
        openProjectHome(item.project.id, on: item.connection)
    }

    /// 聊天页左上角 ‹ 返回项目主页（优先沿用当前项目上下文，其次按当前话题所属项目推导）
    func backToProjectHome() {
        guard let ref = selectedConversation,
              let connection = connection(for: ref),
              let thread = connection.session.mirror.thread(id: ref.conversationId),
              let projectId = mainNavigation.activeProjectHome?.projectId ?? thread.projectId else { return }
        openProjectHome(projectId, on: connection)
    }

    /// 为项目成员开启懒创建草稿话题并在主区打开其聊天页（发出首条消息才真正创建话题）
    func startProjectDraft(projectId: String, botId: String? = nil, on connection: MacConnection? = nil) {
        let context = mainNavigation.activeProjectHome
        let target = connection ?? pool.connection(for: context?.serverId ?? "") ?? localConnection
        guard let draft = target.session.beginProjectDraft(projectId: projectId, botId: botId) else { return }
        selectConversation(ConversationRef(serverId: target.id, conversationId: draft.id))
    }
}
