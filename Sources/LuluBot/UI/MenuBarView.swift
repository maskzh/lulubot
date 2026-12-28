import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotMenuBarKit
import Observation

/// 原生 AppKit 菜单栏控制器（开发态未打包 Helper 时回退使用，与正式 Helper 共用 `LuluBotMenuBarKit` 渲染逻辑）
@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let state: AppState
    private let onOpenChat: () -> Void
    private let onOpenConversation: (ConversationRef) -> Void
    private let onOpenProject: (ProjectHomeRef) -> Void
    private let onOpenSettings: () -> Void
    /// 彻底退出（连同 herdr-core 中的 Bot）
    private let onQuit: () -> Void

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var menuConversations: [MenuBarIPC.ConversationItem] = []
    private var menuProjects: [MenuBarIPC.ProjectItem] = []

    init(
        state: AppState,
        onOpenChat: @escaping () -> Void,
        onOpenConversation: @escaping (ConversationRef) -> Void,
        onOpenProject: @escaping (ProjectHomeRef) -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.state = state
        self.onOpenChat = onOpenChat
        self.onOpenConversation = onOpenConversation
        self.onOpenProject = onOpenProject
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        menu.delegate = self
        // 不静态绑定 statusItem.menu，改由按钮点击时直接 popUp，避免 .regular 策略下全屏 Space 拦截系统菜单栏追踪
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(handleStatusButtonClick(_:))
            button.sendAction(on: [.leftMouseDown, .rightMouseDown])
        }
        observeIconState()
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        menuNeedsUpdate(menu)
        let origin = NSPoint(x: 0, y: sender.bounds.height + 4)
        menu.popUp(positioning: nil, at: origin, in: sender)
    }

    private func observeIconState() {
        withObservationTracking {
            let payload = state.menuBarStatePayload()
            MenuBarStatusRenderer.apply(
                to: statusItem,
                hasActiveTasks: payload.hasActiveTasks,
                totalUnread: payload.totalUnread
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeIconState() }
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        let payload = state.menuBarStatePayload()
        menuConversations = payload.conversations
        menuProjects = payload.projects
        MenuBarMenuBuilder.populate(
            menu: menu,
            conversations: menuConversations,
            projects: menuProjects,
            quickEntryHotKey: state.quickEntryHotKey,
            target: self,
            openChatAction: #selector(handleOpenChat),
            openConversationAction: #selector(handleOpenConversation(_:)),
            openProjectAction: #selector(handleOpenProject(_:)),
            openSettingsAction: #selector(handleOpenSettings),
            quitAction: #selector(handleQuit)
        )
    }

    @objc private func handleOpenChat() {
        onOpenChat()
    }

    @objc private func handleOpenConversation(_ sender: NSMenuItem) {
        guard menuConversations.indices.contains(sender.tag) else { return }
        let item = menuConversations[sender.tag]
        onOpenConversation(ConversationRef(serverId: item.serverId ?? MenuBarIPC.localServerId, conversationId: item.id))
    }

    @objc private func handleOpenProject(_ sender: NSMenuItem) {
        guard menuProjects.indices.contains(sender.tag) else { return }
        let item = menuProjects[sender.tag]
        onOpenProject(ProjectHomeRef(serverId: item.serverId ?? MenuBarIPC.localServerId, projectId: item.id))
    }

    @objc private func handleOpenSettings() {
        onOpenSettings()
    }

    @objc private func handleQuit() {
        onQuit()
    }
}
