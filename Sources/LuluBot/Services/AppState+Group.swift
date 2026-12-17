import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

// MARK: - 群聊：创建、发言、投递与收尾

extension AppState {
    /// 按会话 id 与所属连接找对话对象（Bot 或群）
    func target(for id: String, on connection: MacConnection) -> ChatTarget? {
        connection.session.mirror.target(for: id)
    }

    /// 按跨服引用找对话对象
    func target(for ref: ConversationRef) -> ChatTarget? {
        connection(for: ref)?.session.mirror.target(for: ref.conversationId)
    }

    /// 对话里的 Bot：单聊是它自己，群聊是群成员（已删除的 Bot 跳过）
    func members(of target: ChatTarget, on connection: MacConnection) -> [Bot] {
        connection.session.mirror.members(of: target)
    }

    /// 群里正在处理的成员及其最早的进行中任务开始时间（按开始先后）
    func busyMembers(of group: BotGroup, on connection: MacConnection) -> [(bot: Bot, startedAt: Date)] {
        connection.session.mirror.busyMembers(of: group)
    }

    func selectGroup(_ group: BotGroup, serverId: String = ServerIdentifier.local) {
        selectConversation(ConversationRef(serverId: serverId, conversationId: group.id))
    }

    func createGroup(_ draft: GroupDraft, on connection: MacConnection) {
        Task { @MainActor in
            if let group = await connection.session.createGroup(draft) {
                selectConversation(ConversationRef(serverId: connection.id, conversationId: group.id))
            }
        }
    }

    func deleteGroup(_ group: BotGroup, on connection: MacConnection) {
        send(.deleteGroup(group), on: connection)
    }

    func renameGroup(_ group: BotGroup, to name: String, on connection: MacConnection) {
        send(.renameGroup(group, name: name), on: connection)
    }

    func removeMember(_ bot: Bot, from group: BotGroup, on connection: MacConnection) {
        send(.removeMember(bot, group: group), on: connection)
    }

    /// 发送群输入框里的草稿（与 iOS 共用 `EngineSession.submitDraft`）
    func dispatchGroupDraft(_ group: BotGroup, on connection: MacConnection) {
        Task { await connection.session.submitDraft(to: .group(group)) }
    }
}
