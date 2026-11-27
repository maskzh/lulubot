import AppKit
import AgentBotCore
import SwiftUI

/// AgentBot 应用入口：菜单栏 + 浮动聊天主面板 + 复用 ManagedWindow 承载的应用设置与 Bot 详情
@main
struct AgentBotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                state: delegate.appState,
                onOpenChat: { delegate.toggleQuickEntry(forceShow: true) },
                onOpenBotChat: { delegate.openBotConversation($0) },
                onNewBot: {
                    delegate.appState.startBotCreationWithLead()
                    delegate.toggleQuickEntry(forceShow: true)
                },
                onOpenSettings: { delegate.showSettings() }
            )
        } label: {
            Image(nsImage: delegate.appState.activeTaskCount > 0 ? MenuBarIcon.active : MenuBarIcon.idle)
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    private let hotKeyManager = HotKeyManager()
    private var chatPanel: FloatingPanel?
    private let settingsNav = SettingsNavigationState()

    private let settingsWindow = ManagedWindow<SettingsView>(
        toolbarIdentifier: "AgentBotSettingsToolbar",
        minSize: NSSize(width: 640, height: 480),
        initialSize: NSSize(width: 680, height: 540)
    )
    private let botSettingsWindow = ManagedWindow<BotSettingsView>(
        toolbarIdentifier: "AgentBotBotSettingsToolbar",
        styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
        hideTitle: false,
        minSize: NSSize(width: 400, height: 460),
        initialSize: NSSize(width: 440, height: 540)
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        appState.onPresentResult = { [weak self] task in
            self?.appState.focusConversation(for: task.botId)
            self?.presentChatPanel(captureContext: false, dismissOnBlur: false, activateKeyboard: false)
        }

        hotKeyManager.registerDefaultHotKey { [weak self] in
            self?.toggleQuickEntry(forceShow: false)
        }

        if ProcessInfo.processInfo.environment["AGENTBOT_DEBUG_UI"] == "1" {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.maskzh.AgentBot.debugRoute"),
                object: nil,
                queue: .main
            ) { [weak self] note in
                let route = note.object as? String ?? ""
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch route {
                    case "chat": self.toggleQuickEntry(forceShow: true)
                    case "mention":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.draftPrompt = "@"
                    case "bot":
                        if let bot = self.appState.selectedBot { self.showBotSettings(for: bot) }
                    case "settings-general": self.showSettings(section: .general)
                    case "settings-capabilities": self.showSettings(section: .capabilities)
                    case "settings-ocr": self.showSettings(section: .ocr)
                    case "settings-agents": self.showSettings(section: .agents)
                    case let r where r.hasPrefix("select-"):
                        self.appState.selectedBotId = self.appState.bots.first { $0.name == r.dropFirst(7) }?.id
                    case let r where r.hasPrefix("draft-"):
                        self.appState.draftPrompt = String(r.dropFirst(6))
                    case let r where r.hasPrefix("resize-"):
                        let parts = r.dropFirst(7).split(separator: "x").compactMap { Double($0) }
                        if parts.count == 2, let panel = self.chatPanel {
                            panel.setFrame(NSRect(x: panel.frame.minX, y: panel.frame.maxY - parts[1], width: parts[0], height: parts[1]), display: true)
                        }
                    case "snapshot-sidebar-rows":
                        self.snapshotSidebarRows()
                    case let r where r.hasPrefix("snapshot-"):
                        Self.snapshotVisibleWindows(tag: String(r.dropFirst(9)))
                    default: break
                    }
                }
            }
        }
    }

    /// 调试验收：把本 App 可见窗口离屏渲染为 PNG（锁屏或无屏幕录制权限时也可用；不含 Liquid Glass 效果）
    private static func snapshotVisibleWindows(tag: String) {
        guard let dir = ProcessInfo.processInfo.environment["AGENTBOT_SNAPSHOT_DIR"] else { return }
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(tag)-\(index).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    /// 调试验收：侧边栏位于 Liquid Glass 容器内无法离屏渲染，单独渲染会话行
    private func snapshotSidebarRows() {
        guard let dir = ProcessInfo.processInfo.environment["AGENTBOT_SNAPSHOT_DIR"] else { return }
        let state = appState
        let rows = VStack(spacing: 0) {
            ForEach(state.bots) { bot in
                SidebarBotItem(bot: bot, state: state.status(of: bot).state, isSelected: false)
                    .padding(.horizontal, 16)
            }
        }
        .frame(width: 230)
        .background(.background)
        let host = NSHostingView(rootView: rows)
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir).appendingPathComponent("sidebar-rows.png"))
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.unregister()
    }

    // MARK: - 窗口路由

    func showSettings(section: SettingsSection? = nil) {
        if let section { settingsNav.selection = section }
        appState.permissions.refresh()
        settingsWindow.show(
            title: settingsNav.selection.title,
            rootView: SettingsView(state: appState, navState: settingsNav)
        )
    }

    func showBotSettings(for bot: Bot) {
        botSettingsWindow.show(
            title: bot.name,
            rootView: BotSettingsView(
                botId: bot.id,
                state: appState,
                onDeleted: { [weak self] in self?.botSettingsWindow.close() }
            )
        )
    }

    func toggleQuickEntry(forceShow: Bool) {
        if let panel = chatPanel, panel.isVisible, !forceShow {
            panel.orderOut(nil)
            return
        }
        appState.beginQuickEntry()
        presentChatPanel(captureContext: true, dismissOnBlur: true, activateKeyboard: true)
    }

    func openBotConversation(_ bot: Bot) {
        appState.focusConversation(for: bot.id)
        presentChatPanel(captureContext: false, dismissOnBlur: false, activateKeyboard: true)
    }

    private func presentChatPanel(captureContext: Bool, dismissOnBlur: Bool, activateKeyboard: Bool) {
        let panel = chatPanel ?? makeChatPanel()
        chatPanel = panel
        panel.onResignKey = dismissOnBlur ? { [weak panel] in
            DispatchQueue.main.async {
                guard let panel, panel.isVisible else { return }
                let focusedOwnWindow = NSApp.isActive && NSApp.keyWindow != nil && NSApp.keyWindow !== panel
                if !focusedOwnWindow { panel.orderOut(nil) }
            }
        } : nil

        if !panel.isVisible {
            panel.orderFrontCentered()
        } else {
            panel.orderFrontRegardless()
        }

        if captureContext {
            Task { @MainActor [weak self, weak panel] in
                try? await Task.sleep(for: .milliseconds(16))
                await self?.appState.prepareQuickEntryContextAsync()
                if activateKeyboard {
                    self?.appState.panelFocusRevision += 1
                    panel?.makeKey()
                }
            }
        } else if activateKeyboard {
            appState.panelFocusRevision += 1
            panel.makeKey()
        }
    }

    private func makeChatPanel() -> FloatingPanel {
        let panel = FloatingPanel(rootView: QuickEntryView(
            state: appState,
            onDismiss: { [weak self] in self?.chatPanel?.orderOut(nil) },
            onOpenBotSettings: { [weak self] bot in self?.showBotSettings(for: bot) },
            onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
            onOpenSettings: { [weak self] in self?.showSettings() },
            onRegionScreenshot: { [weak self] in
                guard let self else { return }
                self.appState.captureRegionScreenshot(
                    hidePanel: { [weak self] in self?.chatPanel?.orderOut(nil) },
                    showPanel: { [weak self] in
                        self?.chatPanel?.orderFrontCentered()
                        self?.appState.panelFocusRevision += 1
                        self?.chatPanel?.makeKey()
                    }
                )
            }
        ))
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    // MARK: - macOS Services 接收入口

    @objc func sendTextToAgentBot(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        appState.prepareContextFromService(selectedText: pboard.string(forType: .string), filePaths: [])
        presentChatPanel(captureContext: false, dismissOnBlur: true, activateKeyboard: true)
    }

    @objc func sendFilesToAgentBot(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentChatPanel(captureContext: false, dismissOnBlur: true, activateKeyboard: true)
    }
}
