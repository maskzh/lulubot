import Foundation
import LuluBotClient
import LuluBotCore

// MARK: - 项目独立窗口：注册、选中同步、草稿路由与窗口置顶

extension AppState {
    /// 注册（或刷新）项目独立窗口状态，并按当前镜像校准选中会话
    func registerProjectWindow(_ windowState: ProjectWindowState) {
        registeredProjectWindows[windowState.windowKey] = windowState
        syncProjectWindow(windowState)
    }

    /// 项目独立窗口关闭：清理未发送草稿并解除草稿归属
    func closeProjectWindow(_ windowState: ProjectWindowState) {
        let session = pool.connection(for: windowState.projectRef.serverId)?.session
        let previous = windowState.selectedThreadId
        projectDraftOwners = projectDraftOwners.filter { $0.value !== windowState }
        windowState.close(session: session)
        if windowState.selectedThreadId != previous { projectWindowSelectionRevision += 1 }
    }

    /// 按当前镜像校准全部（或指定服务器）的项目独立窗口
    func syncProjectWindows(for serverId: String? = nil) {
        for windowState in registeredProjectWindows.values {
            if let serverId, windowState.projectRef.serverId != serverId { continue }
            syncProjectWindow(windowState)
        }
    }

    /// 校准单个项目独立窗口：项目不存在清空选中，当前会话关闭 / 删除时顺延下一条开放会话
    func syncProjectWindow(_ windowState: ProjectWindowState) {
        let previous = windowState.selectedThreadId
        if let connection = pool.connection(for: windowState.projectRef.serverId) {
            windowState.sync(with: connection.session.mirror, session: connection.session)
        } else {
            windowState.markProjectUnavailable(session: nil)
        }
        if windowState.selectedThreadId != previous { projectWindowSelectionRevision += 1 }
    }

    /// 项目独立窗口内选中会话：清理旧草稿、通知与提示，并刷新窗口级聚焦
    func selectProjectWindowThread(_ threadId: String, in windowState: ProjectWindowState, on connection: MacConnection) {
        let previous = windowState.selectedThreadId
        windowState.selectThread(threadId, session: connection.session)
        guard windowState.selectedThreadId != previous else { return }
        projectWindowSelectionRevision += 1
        connection.session.toast = nil
        if let ref = windowState.selectedConversationRef {
            notifications.clearNotifications(for: ref)
        }
        bumpFocus(forWindowKey: windowState.windowKey)
    }

    /// 在项目独立窗口内开启懒创建草稿会话并选中（记录发起窗口以便草稿转正精确路由）
    func startProjectDraft(
        projectId: String,
        botId: String? = nil,
        on connection: MacConnection,
        in windowState: ProjectWindowState
    ) {
        guard let draft = connection.session.beginProjectDraft(projectId: projectId, botId: botId) else { return }
        let previous = windowState.selectedThreadId
        windowState.adoptDraft(draft, session: connection.session)
        projectDraftOwners[draft.id] = windowState
        if windowState.selectedThreadId != previous { projectWindowSelectionRevision += 1 }
        notifications.clearNotifications(for: ConversationRef(serverId: connection.id, conversationId: draft.id))
        bumpFocus(forWindowKey: windowState.windowKey)
    }

    /// 懒创建草稿首次发送转正后的多窗路由：优先交还发起草稿的项目独立窗口，否则更新主窗口选中
    func handleDraftThreadCreated(draftId: String, thread: BotThread, serverId: String) {
        if let owner = projectDraftOwners.removeValue(forKey: draftId) {
            let wasSelected = owner.selectedThreadId == draftId
            owner.handleDraftPromoted(draftId: draftId, threadId: thread.id)
            if wasSelected {
                projectWindowSelectionRevision += 1
                bumpFocus(forWindowKey: owner.windowKey)
            }
            notifications.clearNotifications(for: ConversationRef(serverId: serverId, conversationId: thread.id))
            return
        }
        let draftRef = ConversationRef(serverId: serverId, conversationId: draftId)
        guard selectedConversation == draftRef else { return }
        selectConversation(ConversationRef(serverId: serverId, conversationId: thread.id))
    }
}
