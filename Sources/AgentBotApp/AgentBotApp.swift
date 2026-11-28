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
                onNewBot: { agent in
                    delegate.appState.createBot(agent: agent)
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
    /// 各 Bot 的独立聊天窗口（双击主窗口头像或从菜单栏点击 Bot 时打开，按 botId 复用）
    private var botPanels: [String: FloatingPanel] = [:]
    private let settingsNav = SettingsNavigationState()

    private let settingsWindow = ManagedWindow<SettingsView>(
        toolbarIdentifier: "AgentBotSettingsToolbar",
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        hideTitle: true,
        minSize: NSSize(width: 520, height: 480),
        initialSize: NSSize(width: 580, height: 580)
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        appState.onPresentResult = { [weak self] task in
            guard let self else { return }
            // 对应 Bot 的独立窗口或主窗口已打开时不打断用户当前对话
            if self.botPanels[task.botId]?.isVisible == true { return }
            if self.chatPanel?.isVisible == true { return }
            self.appState.focusConversation(for: task.botId)
            self.presentChatPanel(captureContext: false, activateKeyboard: false)
        }
        appState.systemService.onOpenBotFromNotification = { [weak self] botId in
            guard let self else { return }
            if let bot = self.appState.bots.first(where: { $0.id == botId }) {
                self.openBotWindow(bot)
            } else {
                self.appState.focusConversation(for: botId)
                self.presentChatPanel(captureContext: false, activateKeyboard: true)
            }
        }

        observeHotKeys()
        // 无菜单栏的 accessory App 没有「设置…」菜单项，⌘, 需要自行响应
        // 聊天窗口内 ⌘1…⌘9 按头像栏顺序切换 Bot
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.appState.isRecordingHotKey,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let key = event.charactersIgnoringModifiers else { return event }
            if key == "," {
                self.showSettings()
                return nil
            }
            if key.lowercased() == "k" {
                if event.window === self.chatPanel {
                    self.appState.moreMenuToggleRevision += 1
                    return nil
                }
                if let botId = self.botPanels.first(where: { $0.value === event.window })?.key {
                    self.appState.moreMenuToggleByBot[botId, default: 0] += 1
                    return nil
                }
            }
            if let number = Int(key), (1...9).contains(number), event.window === self.chatPanel,
               self.appState.bots.indices.contains(number - 1) {
                self.appState.selectBot(self.appState.bots[number - 1])
                return nil
            }
            return event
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
                    case "more":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.moreMenuToggleRevision += 1
                    case "mention":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.draftPrompt = "@"
                    case "demo-pills":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.setDraftPlainText("帮我看下", for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .screenshot, title: "框选截图", symbol: "crop", detail: "示例截图"), for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .calendar, title: "近期日程", symbol: "calendar", detail: "今明两天日程"), for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .tool, title: "memory", symbol: "wrench.and.screwdriver", detail: "MCP 工具", referenceName: "memory"), for: self.appState.selectedBot?.id)
                        self.appState.appendTextTrigger("里的重点", for: self.appState.selectedBot?.id)
                    case "bot":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.botInfoToggleRevision += 1
                    case "settings-general": self.showSettings(section: .general)
                    case "settings-capabilities": self.showSettings(section: .capabilities)
                    case "settings-agents": self.showSettings(section: .agents)
                    case let r where r.hasPrefix("select-"):
                        self.appState.selectedBotId = self.appState.bots.first { $0.name == r.dropFirst(7) }?.id
                    case let r where r.hasPrefix("draft-"):
                        self.appState.draftPrompt = String(r.dropFirst(6))
                    case "send": self.appState.dispatchDraft()
                    case let r where r.hasPrefix("new-"):
                        if let agent = self.appState.agents.first(where: { $0.id == r.dropFirst(4) }) {
                            self.appState.createBot(agent: agent)
                        }
                    case let r where r.hasPrefix("resize-"):
                        let parts = r.dropFirst(7).split(separator: "x").compactMap { Double($0) }
                        if parts.count == 2, let panel = self.chatPanel {
                            panel.setFrame(NSRect(x: panel.frame.minX, y: panel.frame.maxY - parts[1], width: parts[0], height: parts[1]), display: true)
                        }
                    case let r where r.hasPrefix("standalone-"):
                        let name = String(r.dropFirst(11))
                        if let bot = self.appState.bots.first(where: { $0.name == name }) ?? self.appState.selectedBot {
                            self.openBotWindow(bot)
                        }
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

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.unregister()
    }

    /// 处理 agentbot:// URL Scheme（如 agentbot://open、agentbot://settings、agentbot://chat?bot=Claude&prompt=...&send=1）
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "agentbot" {
            handleDeepLink(url)
        }
    }

    private func handleDeepLink(_ url: URL) {
        let host = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let query = Dictionary(
            (components?.queryItems ?? []).compactMap { item in item.value.map { (item.name.lowercased(), $0) } },
            uniquingKeysWith: { _, latest in latest }
        )
        switch host {
        case "settings":
            let section: SettingsSection? = switch query["section"]?.lowercased() {
            case "agents": .agents
            case "capabilities": .capabilities
            case "general": .general
            default: nil
            }
            showSettings(section: section)
        case "chat", "open", "":
            if let botName = query["bot"],
               let target = appState.bots.first(where: { $0.name.localizedCaseInsensitiveCompare(botName) == .orderedSame || $0.id == botName }) {
                appState.focusConversation(for: target.id)
            }
            if let prompt = query["prompt"], !prompt.isEmpty {
                appState.draftPrompt = prompt
            }
            presentChatPanel(captureContext: false, activateKeyboard: true)
            if query["send"] == "1" || query["send"]?.lowercased() == "true" {
                appState.dispatchDraft()
            }
        default:
            presentChatPanel(captureContext: false, activateKeyboard: true)
        }
    }

    // MARK: - 窗口路由

    func showSettings(section: SettingsSection? = nil) {
        if let section { settingsNav.selection = section }
        appState.permissions.refresh()
        settingsWindow.show(
            title: "设置",
            rootView: SettingsView(state: appState, navState: settingsNav)
        )
    }

    private func closeStandalonePanel(for botId: String) {
        if let panel = botPanels.removeValue(forKey: botId) {
            panel.orderOut(nil)
        }
    }

    func toggleQuickEntry(forceShow: Bool) {
        if let panel = chatPanel, panel.isVisible, !forceShow, panel.isKeyWindow {
            panel.orderOut(nil)
            return
        }
        appState.beginQuickEntry()
        presentChatPanel(captureContext: true, activateKeyboard: true)
    }

    // MARK: - 全局快捷键

    /// 当前已注册的唤起快捷键，未变化时不重复注册
    private var registeredHotKey: HotKeyCombo?

    /// 注册唤起快捷键；设置变化或录制快捷键时自动重新注册
    private func observeHotKeys() {
        withObservationTracking {
            registerHotKeys()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeHotKeys() }
        }
    }

    private func registerHotKeys() {
        // 录制期间暂停，避免按下当前组合时触发唤起
        let wanted = appState.isRecordingHotKey ? nil : appState.quickEntryHotKey
        guard wanted != registeredHotKey else { return }
        registeredHotKey = wanted
        let action: @MainActor () -> Void = { [weak self] in self?.toggleQuickEntry(forceShow: false) }
        let failed = hotKeyManager.replaceAll(wanted.map { [($0, action)] } ?? [])
        if wanted != nil { appState.isQuickEntryHotKeyUnavailable = !failed.isEmpty }
    }

    /// 菜单栏点击某个 Bot 时直接打开其独立窗口
    func openBotConversation(_ bot: Bot) {
        openBotWindow(bot)
    }

    /// 打开或聚焦指定 Bot 的独立聊天窗口（无左侧栏，独立草稿与上下文）
    func openBotWindow(_ bot: Bot) {
        let botId = bot.id
        let panel: FloatingPanel
        if let existing = botPanels[botId] {
            panel = existing
        } else {
            let created = makeStandaloneBotPanel(for: bot)
            botPanels[botId] = created
            panel = created
        }

        let visibleStandaloneCount = botPanels.values.filter(\.isVisible).count
        if !panel.isVisible {
            panel.orderFrontCentered(cascadeIndex: visibleStandaloneCount + 1)
        } else {
            panel.orderFrontRegardless()
        }
        appState.bumpFocus(for: botId)
        NSApp.activate()
        panel.makeKey()
    }

    private func makeStandaloneBotPanel(for bot: Bot) -> FloatingPanel {
        let botId = bot.id
        let panel = FloatingPanel(
            rootView: BotStandaloneView(
                botId: botId,
                state: appState,
                onDismiss: { [weak self] in self?.botPanels[botId]?.orderOut(nil) },
                onFocusInMainWindow: { [weak self] target in
                    self?.appState.focusConversation(for: target.id)
                    self?.presentChatPanel(captureContext: false, activateKeyboard: true)
                },
                onBotDeleted: { [weak self] deletedId in self?.closeStandalonePanel(for: deletedId) },
                onOpenSettings: { [weak self] in self?.showSettings() },
                onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
                onRegionScreenshot: { [weak self] in
                    guard let self else { return }
                    self.appState.captureRegionScreenshot(
                        for: botId,
                        hidePanel: { [weak self] in self?.botPanels[botId]?.orderOut(nil) },
                        showPanel: { [weak self] in
                            self?.botPanels[botId]?.orderFrontRegardless()
                            self?.appState.bumpFocus(for: botId)
                            NSApp.activate()
                            self?.botPanels[botId]?.makeKey()
                        }
                    )
                }
            ),
            toolbarIdentifier: "AgentBotStandalone-\(botId)",
            initialSize: FloatingPanel.standaloneDefaultSize,
            minSize: FloatingPanel.standaloneMinSize
        )
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    private func presentChatPanel(captureContext: Bool, activateKeyboard: Bool) {
        let panel = chatPanel ?? makeChatPanel()
        chatPanel = panel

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
                    // 选中内容已采集完，激活窗口（工具栏、红绿灯呈激活态）
                    NSApp.activate()
                    panel?.makeKey()
                }
            }
        } else if activateKeyboard {
            appState.panelFocusRevision += 1
            NSApp.activate()
            panel.makeKey()
        }
    }

    private func makeChatPanel() -> FloatingPanel {
        let panel = FloatingPanel(rootView: QuickEntryView(
            state: appState,
            onDismiss: { [weak self] in self?.chatPanel?.orderOut(nil) },
            onOpenBotWindow: { [weak self] bot in self?.openBotWindow(bot) },
            onBotDeleted: { [weak self] deletedId in self?.closeStandalonePanel(for: deletedId) },
            onOpenSettings: { [weak self] in self?.showSettings() },
            onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
            onRegionScreenshot: { [weak self] in
                guard let self else { return }
                let botId = self.appState.selectedBot?.id
                self.appState.captureRegionScreenshot(
                    for: botId,
                    hidePanel: { [weak self] in self?.chatPanel?.orderOut(nil) },
                    showPanel: { [weak self] in
                        self?.chatPanel?.orderFrontCentered()
                        self?.appState.bumpFocus(for: botId)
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
        presentChatPanel(captureContext: false, activateKeyboard: true)
    }

    @objc func sendFilesToAgentBot(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentChatPanel(captureContext: false, activateKeyboard: true)
    }
}
