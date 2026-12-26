import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit

// MARK: - 项目：跨服列表、打开落点与创建

extension AppState {
    /// 跨服活跃项目列表（侧栏项目分区用）
    var activeProjectItems: [ServerProjectItem<ConversationModels>] {
        pool.activeProjectItems()
    }

    /// 跨服已归档项目只读列表（侧栏底部 popover 用）
    var archivedProjectEntries: [ArchivedProjectEntry] {
        pool.archivedProjectItems().map { item in
            ArchivedProjectEntry(
                project: item.project,
                serverId: item.connection.id,
                serverName: serverTitle(for: item.connection.id),
                leadName: item.overview.leadName
            )
        }
    }

    /// 当前选中会话所属项目
    func selectedProject(on connection: MacConnection) -> Project? {
        guard let ref = selectedConversationRef, ref.serverId == connection.id,
              let target = connection.session.mirror.target(for: ref.conversationId) else { return nil }
        return connection.session.mirror.project(for: target.thread)
    }

    /// 点击侧栏项目：直接落到 Lead 在该项目内的话题（活跃项目缺失时自动新建 Lead 话题），并切到对应聊天页
    func openProject(_ project: Project, on connection: MacConnection, createIfMissing: Bool = true) {
        Task { @MainActor in
            guard let threadId = await connection.session.openProjectThread(for: project, createIfMissing: createIfMissing) else {
                connection.session.toast = L("没有可查看的话题", "No topic to open")
                return
            }
            selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
        }
    }

    /// 点击已归档项目：打开其只读可读话题（不自动新建）
    func openArchivedProject(_ entry: ArchivedProjectEntry) {
        guard let connection = pool.connection(for: entry.serverId) else { return }
        openProject(entry.project, on: connection, createIfMissing: false)
    }

    /// 在项目内为某成员新建话题并切过去
    func startProjectTopic(for bot: Bot, in project: Project, on connection: MacConnection) {
        Task { @MainActor in
            guard let thread = await connection.session.createProjectThread(botId: bot.id, in: project) else { return }
            selectConversation(ConversationRef(serverId: connection.id, conversationId: thread.id))
        }
    }

    /// 打开某成员在项目内的默认话题（无则新建）
    func openMemberDefaultTopic(for bot: Bot, in project: Project, on connection: MacConnection) {
        Task { @MainActor in
            if let threadId = await connection.session.openDefaultProjectTopic(for: bot, in: project) {
                selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
            }
        }
    }

    /// 新建项目并在成功后跳到 Lead 话题
    func createProjectAndOpen(name: String, dir: String?, leadBotId: String?, on connection: MacConnection) async -> Project? {
        guard let project = await connection.session.createProject(name: name, dir: dir, leadBotId: leadBotId) else { return nil }
        if let threadId = await connection.session.openProjectThread(for: project) {
            selectConversation(ConversationRef(serverId: connection.id, conversationId: threadId))
        }
        return project
    }

    /// 新建项目可选的 Lead 候选（长期角色优先，没有长期角色时退回全部 Bot）
    func projectLeadCandidates(on connection: MacConnection) -> [Bot] {
        let mirror = connection.session.mirror
        return mirror.longTermBots.isEmpty ? mirror.bots : mirror.longTermBots
    }

    /// 新建项目默认 Lead：优先全局 Lead，其次第一位候选
    func defaultProjectLeadId(on connection: MacConnection) -> String? {
        let candidates = projectLeadCandidates(on: connection)
        return candidates.first { $0.isLead }?.id ?? candidates.first?.id
    }
}
