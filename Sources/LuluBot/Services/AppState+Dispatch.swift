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
        data: [String: A2UIValue]?
    ) {
        send(.submitSurfaceAction(surface, actionName: actionName, context: context, data: data))
    }

    func dismissSurface(_ surface: BotSurface) { send(.dismissSurface(surface)) }
    func answerBlocked(_ bot: Bot, text: String) { send(.answerBlocked(bot, text: text)) }
    func respondToPermission(_ bot: Bot, allow: Bool) { send(.respondToPermission(bot, allow: allow)) }

    // MARK: - 任务投递

    func dispatchDraft(for targetBot: Bot? = nil) {
        guard let bot = targetBot ?? selectedBot else {
            statusBanner = L("请先创建一个 Bot", "Create a Bot first")
            return
        }
        guard drafts.hasContent(for: bot.id) else {
            statusBanner = L("请输入指令或附加内容", "Enter a message or attach content")
            return
        }
        isDispatching = true
        statusBanner = nil
        Task { @MainActor in
            do {
                try await session.sendDraft(to: .bot(bot), mentionCatalog: buildMentionCatalog(for: bot))
            } catch {
                statusBanner = L("投递失败：\(error.localizedDescription)", "Delivery failed: \(error.localizedDescription)")
            }
            isDispatching = false
        }
    }

    /// 重新投递失败或已停止的任务（复用原 inbox 与上下文）
    func retryTask(_ task: DispatchTask) { send(.retryTask(task)) }

    /// 停止当前任务（并中断运行中的 Agent）
    func cancelTask(_ task: DispatchTask) { send(.cancelTask(task)) }

    /// 停止对话里所有进行中的任务（群聊为全部成员）
    func stopConversation(_ conversationId: String) { send(.stopConversation(conversationId)) }
}
