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

    func answerBlocked(threadId: String, text: String, on connection: MacConnection? = nil) {
        send(.answerBlocked(threadId: threadId, text: text), on: connection)
    }

    func respondToPermission(threadId: String, allow: Bool, on connection: MacConnection? = nil) {
        send(.respondToPermission(threadId: threadId, allow: allow), on: connection)
    }

    // MARK: - 任务投递

    /// 发送话题草稿（与 iOS 共用 `EngineSession.submitDraft`）
    func dispatchDraft(for target: ChatTarget, connection: MacConnection? = nil, sendNow: Bool = false) {
        let resolvedConnection = connection ?? selectedConversationItem?.connection ?? selectedConnectionOrLocal
        Task { await resolvedConnection.session.submitDraft(to: target, sendNow: sendNow) }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask, on connection: MacConnection? = nil) {
        send(.retryTask(task), on: connection)
    }

    /// 停止当前任务（并中断运行中的 Agent）
    func cancelTask(_ task: DispatchTask, on connection: MacConnection? = nil) {
        send(.cancelTask(task), on: connection)
    }

    /// 停止话题里所有进行中的任务
    func stopConversation(_ threadId: String, on connection: MacConnection? = nil) {
        send(.stopConversation(threadId: threadId), on: connection)
    }
}
