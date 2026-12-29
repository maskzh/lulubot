import AppKit
import Foundation
import LuluBotCore
import LuluBotMenuBarKit

/// 独立菜单栏 Helper 进程（纯 .accessory / LSUIElement = true）：
/// 永远不切换 .regular，确保 macOS 全屏 Space 中菜单栏图标 100% 稳定显示与点击展开。
/// 绑定主进程 PID，主进程退出或崩溃时自动退出。
@MainActor
final class MenuBarHelperDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let menu = NSMenu()
    private var statusItem: NSStatusItem?
    private var quickEntryHotKey: HotKeyCombo?
    private var statePayload: MenuBarIPC.StatePayload?
    private var parentMonitor: DispatchSourceProcess?

    private var activeConversations: [MenuBarIPC.ConversationItem] {
        statePayload?.conversations ?? []
    }

    private var activeProjects: [MenuBarIPC.ProjectItem] {
        statePayload?.projects ?? []
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        attachParentExitMonitor()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        menu.delegate = self
        item.menu = menu
        statusItem = item
        updateStatusButton()

        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(
            forName: Notification.Name(MenuBarIPC.stateNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let payloadText = note.object as? String ?? ""
            MainActor.assumeIsolated {
                guard let self else { return }
                if let decoded = MenuBarIPC.decodeState(from: payloadText) {
                    self.statePayload = decoded
                    self.applySettings(from: decoded)
                    self.updateStatusButton()
                }
            }
        }
    }

    private func attachParentExitMonitor() {
        let args = CommandLine.arguments
        guard let idx = args.firstIndex(of: "--parent-pid"),
              args.indices.contains(idx + 1),
              let pid = pid_t(args[idx + 1]),
              pid > 1 else { return }
        if kill(pid, 0) != 0 {
            NSApp.terminate(nil)
            return
        }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler {
            NSApp.terminate(nil)
        }
        source.resume()
        parentMonitor = source
    }

    /// 应用主应用同步来的语言与快捷键设置
    private func applySettings(from payload: MenuBarIPC.StatePayload) {
        L10n.preferredLanguage = payload.language
        quickEntryHotKey = payload.quickEntryHotKey
    }

    private func updateStatusButton() {
        guard let statusItem else { return }
        MenuBarStatusRenderer.apply(
            to: statusItem,
            hasActiveTasks: statePayload?.hasActiveTasks ?? false,
            totalUnread: statePayload?.totalUnread ?? 0
        )
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        MenuBarMenuBuilder.populate(
            menu: menu,
            conversations: activeConversations,
            projects: activeProjects,
            quickEntryHotKey: quickEntryHotKey,
            target: self,
            openChatAction: #selector(handleOpenChat),
            openConversationAction: #selector(handleOpenConversation(_:)),
            openProjectAction: #selector(handleOpenProject(_:)),
            openSettingsAction: #selector(handleOpenSettings),
            quitAction: #selector(handleQuit)
        )
    }

    /// 宿主 LuluBot.app 路径（LuluBot.app/Contents/Helpers/LuluBotMenuBar.app 向上 3 级）
    private var hostAppURL: URL? {
        let candidate = Bundle.main.bundleURL
            .deletingLastPathComponent() // Helpers
            .deletingLastPathComponent() // Contents
            .deletingLastPathComponent() // LuluBot.app
        return candidate.pathExtension == "app" ? candidate : nil
    }

    @objc private func handleOpenChat() {
        openInHostApp(url: URL(string: "lulu://open"), fallbackAction: .openChat)
    }

    @objc private func handleOpenConversation(_ sender: NSMenuItem) {
        let items = activeConversations
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        let serverId = item.serverId ?? MenuBarIPC.localServerId
        let action = MenuBarIPC.Action.openConversation(serverId: serverId, id: item.id)
        if statePayload?.openTarget == .standaloneWindow {
            // 独立窗口允许直接在当前全屏 Space 上方打开，不切走全屏 Space
            postAction(action)
        } else {
            openInHostApp(
                url: ConversationDeepLink.openURL(conversationId: item.id, serverId: serverId),
                fallbackAction: action
            )
        }
    }

    @objc private func handleOpenProject(_ sender: NSMenuItem) {
        let items = activeProjects
        guard items.indices.contains(sender.tag) else { return }
        let item = items[sender.tag]
        let serverId = item.serverId ?? MenuBarIPC.localServerId
        let action = MenuBarIPC.Action.openProject(serverId: serverId, id: item.id)
        if statePayload?.openTarget == .standaloneWindow {
            // 项目独立窗口与 Bot 独立窗口一致：直接在当前全屏 Space 上方打开，不切走全屏 Space
            postAction(action)
        } else {
            openInHostApp(
                url: ConversationDeepLink.openURL(projectId: item.id, serverId: serverId),
                fallbackAction: action
            )
        }
    }

    @objc private func handleOpenSettings() {
        openInHostApp(url: URL(string: "lulu://settings"), fallbackAction: .openSettings)
    }

    @objc private func handleQuit() {
        postAction(.quitCompletely)
    }

    /// 打开主窗口 / 设置需从全屏 Space 切回桌面 Space：走 LaunchServices（NSWorkspace.open with activates=true）
    /// 由系统级权限激活宿主 App 并切换 Space，绕开 macOS 14+ 对后台进程 NSApp.activate() 的协作式激活限制
    private func openInHostApp(url: URL?, fallbackAction: MenuBarIPC.Action) {
        guard let url, let appURL = hostAppURL else {
            postAction(fallbackAction)
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, error in
            if error != nil {
                Task { @MainActor in
                    self.postAction(fallbackAction)
                }
            }
        }
    }

    private func postAction(_ action: MenuBarIPC.Action) {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(MenuBarIPC.actionNotificationName),
            object: action.rawPayload,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}

let app = NSApplication.shared
let delegate = MenuBarHelperDelegate()
app.delegate = delegate
app.run()
