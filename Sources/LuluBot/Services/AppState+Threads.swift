import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotKit

// MARK: - 话题：寻址、新建、重命名与关闭

extension AppState {
    /// 按话题 id 与所属连接找对话对象
    func target(for id: String, on connection: MacConnection) -> ChatTarget? {
        connection.session.mirror.target(for: id)
    }

    /// 按跨服引用找对话对象
    func target(for ref: ConversationRef) -> ChatTarget? {
        connection(for: ref)?.session.mirror.target(for: ref.conversationId)
    }

    /// 在该 Bot 下新建话题并切换过去：项目内走懒创建草稿页，单聊沿用立即创建（`EngineSession.startNewTopic`）
    func startNewTopic(for bot: Bot, from threadId: String? = nil, on connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        if let threadId, let projectId = target.session.mirror.thread(id: threadId)?.projectId {
            startProjectDraft(projectId: projectId, botId: bot.id, on: target)
            return
        }
        Task { @MainActor in
            guard let targetThreadId = await target.session.startNewTopic(botId: bot.id, fromThreadId: threadId) else { return }
            selectConversation(ConversationRef(serverId: target.id, conversationId: targetThreadId))
        }
    }

    /// 重命名话题（服务端广播 threads 事件更新镜像）
    func renameThread(_ thread: BotThread, to title: String, on connection: MacConnection) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != thread.title else { return }
        connection.session.perform(.renameThread(threadId: thread.id, title: trimmed))
    }

    /// 关闭话题（默认话题不可关闭；当前正打开时由 `ensureValidSelection` 顺延到可用话题）
    func closeThread(_ thread: BotThread, on connection: MacConnection) {
        guard !thread.isDefault else { return }
        connection.session.perform(.closeThread(threadId: thread.id))
    }
}
