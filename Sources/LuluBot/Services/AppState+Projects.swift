import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign

// MARK: - 项目：跨服列表与打开落点

extension AppState {
    /// 跨服活跃项目列表（侧栏项目分区用）
    var activeProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.activeProjectItems()
    }

    /// 跨服已归档项目只读列表（侧栏底部 popover 用）
    var archivedProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.archivedProjectItems()
    }

    /// 当前选中会话所属项目
    func selectedProject(on connection: MacConnection) -> Project? {
        guard let ref = selectedConversationRef, ref.serverId == connection.id,
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        return connection.session.mirror.project(for: target.thread)
    }

    /// 点击项目：由共享引擎会话解析落点话题后切到对应聊天页
    func openProject(_ projectId: String, on connection: MacConnection) {
        Task { @MainActor in
            guard let threadId = await connection.session.openProjectThread(for: projectId) else { return }
            selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
        }
    }

    /// 点击已归档项目：打开其只读可读话题
    func openArchivedProject(_ item: ServerProjectItem<ConversationModels>) {
        openProject(item.project.id, on: item.connection)
    }

    /// 在项目内为某成员新建话题并切过去
    func startProjectTopic(for bot: Bot, in project: Project, on connection: MacConnection) {
        Task { @MainActor in
            guard let thread = await connection.session.createProjectThread(botId: bot.id, projectId: project.id) else { return }
            selectConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
        }
    }
}
