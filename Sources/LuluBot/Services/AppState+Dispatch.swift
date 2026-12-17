import LuluBotClient
import LuluBotCore
import LuluBotKit
import Foundation

// MARK: - 任务投递与 Bot 交互回应

extension AppState {
    // MARK: - Bot 的交互卡片与授权

    func submitSurfaceAction(
        _ surface: BotSurface,
        actionName: String,
        context: [String: A2UIValue]?,
        data: [String: A2UIValue]?,
        on connection: MacConnection? = nil
    ) {
        send(.submitSurfaceAction(surface, actionName: actionName, context: context, data: data), on: connection)
    }

    func dismissSurface(_ surface: BotSurface, on connection: MacConnection? = nil) {
        send(.dismissSurface(surface), on: connection)
    }

    func answerBlocked(_ bot: Bot, text: String, on connection: MacConnection? = nil) {
        send(.answerBlocked(bot, text: text), on: connection)
    }

    func respondToPermission(_ bot: Bot, allow: Bool, on connection: MacConnection? = nil) {
        send(.respondToPermission(bot, allow: allow), on: connection)
    }

    // MARK: - 任务投递

    /// 发送单聊草稿（与 iOS 共用 `EngineSession.submitDraft`）
    func dispatchDraft(for targetBot: Bot? = nil, connection: MacConnection? = nil, sendNow: Bool = false) {
        let selectedItem = selectedConversationItem
        let resolvedConnection = connection ?? selectedItem?.connection ?? selectedConnectionOrLocal
        let bot: Bot? = targetBot
            ?? (connection == nil ? selectedItem?.target.bot : nil)
            ?? (resolvedConnection.id == ServerIdentifier.local ? selectedBot : nil)
        guard let bot else {
            resolvedConnection.session.toast = L("请先创建一个 Bot", "Create a Bot first")
            return
        }
        Task { await resolvedConnection.session.submitDraft(to: .bot(bot), sendNow: sendNow) }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask, on connection: MacConnection? = nil) {
        send(.retryTask(task), on: connection)
    }

    /// 停止当前任务（并中断运行中的 Agent）
    func cancelTask(_ task: DispatchTask, on connection: MacConnection? = nil) {
        send(.cancelTask(task), on: connection)
    }

    /// 停止对话里所有进行中的任务（群聊为全部成员）
    func stopConversation(_ conversationId: String, on connection: MacConnection? = nil) {
        send(.stopConversation(conversationId), on: connection)
    }
}
