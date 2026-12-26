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

    /// 切换到指定话题
    func selectThread(_ thread: Thread, serverId: String = ServerIdentifier.local) {
        selectConversation(ConversationRef(serverId: serverId, conversationId: thread.id))
    }

    /// 在该 Bot 下新建话题并切换过去（与 iOS 共用 `EngineSession.createThread`）
    func startNewTopic(for bot: Bot, from threadId: String? = nil, on connection: MacConnection? = nil) {
        let target = connection ?? localConnection
        let mirror = target.session.mirror
        let sourceThreadId = threadId ?? mirror.defaultThread(for: bot)?.id ?? bot.id
        if mirror.hasSubagents(forThread: sourceThreadId) {
            target.session.showToast(
                L("子代理运行中，暂无法开启新话题", "A subagent is running. Cannot start a new topic now"),
                conversationId: sourceThreadId
            )
            return
        }
        guard mirror.canStartNewTopic(forThread: sourceThreadId) else { return }
        Task { @MainActor in
            if let thread = await target.session.createThread(botId: bot.id) {
                selectConversation(ConversationRef(serverId: target.id, conversationId: thread.id))
            }
        }
    }

    /// 重命名话题（服务端广播 threads 事件更新镜像）
    func renameThread(_ thread: Thread, to title: String, on connection: MacConnection) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != thread.title else { return }
        connection.session.perform(.renameThread(threadId: thread.id, title: trimmed))
    }

    /// 关闭话题（默认话题不可关闭；当前正打开时由 `ensureValidSelection` 顺延到可用话题）
    func closeThread(_ thread: Thread, on connection: MacConnection) {
        guard !thread.isDefault else { return }
        connection.session.perform(.closeThread(threadId: thread.id))
    }
}
