import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLookUI
import SwiftUI

/// LuluBot 应用入口：菜单栏 + 浮动聊天主面板 + 复用 ManagedWindow 承载的应用设置与 Bot 详情
@main
struct LuluBotApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        // 菜单栏由 AppDelegate 原生 NSStatusItem（StatusBarController）托管，确保在全屏 Space 下稳定显示与展开
        Settings { EmptyView() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    private let hotKeyManager = HotKeyManager()
    /// 全局划词浮条控制器（依赖辅助功能权限与「划词浮条」开关）
    private var selectionPopupController: SelectionPopupController?
    private var statusBarController: StatusBarController?
    /// 独立 .accessory 菜单栏 Helper 进程（纯 LSUIElement，确保全屏 Space 下菜单栏 100% 稳定显示与展开）
    private var menuBarHelperProcess: Process?
    private var lastReportedMenuBarPayload: MenuBarIPC.StatePayload?
    /// Helper 进程冷启动后补发首份状态的延迟时长（确保 Helper 已注册分布式通知监听）
    private static let menuBarInitialSyncDelay: Duration = .milliseconds(400)
    private var chatPanel: FloatingPanel?
    /// 各 Bot 的独立聊天窗口（双击主窗口头像或从菜单栏点击 Bot 时打开，按 botId 复用）
    private var botPanels: [String: FloatingPanel] = [:]
    private let settingsNav = SettingsNavigationState()
    /// 协调系统通知点击与 `applicationShouldHandleReopen` 竞态，防止跳转独立窗口时误弹主窗口
    private var reopenCoordinator = ReopenNotificationCoordinator()
    private var pendingReopenTask: Task<Void, Never>?

    private static let mainPanelAutosaveName = "LuluBotMainPanelFrame"
    private static let settingsWindowAutosaveName = "LuluBotSettingsWindowFrame"
    private static func standaloneAutosaveName(for botId: String) -> String {
        "LuluBotStandaloneFrame-\(botId)"
    }

    private let settingsWindow = ManagedWindow<SettingsView>(
        toolbarIdentifier: "LuluBotSettingsToolbar",
        frameAutosaveName: AppDelegate.settingsWindowAutosaveName,
        styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        hideTitle: true,
        minSize: WindowLayout.settingsMinSize,
        initialSize: WindowLayout.settingsDefaultSize
    )

    /// 允许直接结束主应用进程（菜单栏「退出 Lulu Bot」与系统关机 / 注销）
    private var allowTermination = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        MarkdownImageRendering.render = { alt, url, pixelSize in
            AnyView(InlineMarkdownImageView(alt: alt, url: url, pixelSize: pixelSize))
        }
        // 读 RemoteFiles.revision：远程头像下载完成后重新渲染
        BotAvatarImages.load = { path in
            RemoteFiles.shared.revision >= 0 ? AvatarImageCache.image(at: path).map(Image.init(nsImage:)) : nil
        }
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        // 系统关机 / 注销时允许直接退出
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.allowTermination = true }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        // 焦点感知：用户正在前台查看该 Bot 窗口时抑制重复横幅通知
        appState.notifications.isBotConversationFocused = { [weak self] botId in
            self?.currentFocusedConversationId() == botId
        }
        setupFocusTracking()
        observeDockBadge()
        observeSelectedTargetForFocus()
        // 点击系统通知：按设置打开独立窗口；设为主窗口时，该对话的独立窗口已打开则聚焦它，否则在主窗口直达该对话
        appState.notifications.onOpenBotFromNotification = { [weak self] botId in
            guard let self else { return }
            self.appState.notifications.clearNotifications(for: botId)
            let prefersStandalone = self.appState.featureSettings.notificationOpensIn == .standaloneWindow
            let opensStandalone = self.appState.target(for: botId) != nil
                && (prefersStandalone || self.botPanels[botId]?.isVisible == true)
            let effect = self.reopenCoordinator.handleNotificationClick(
                opensStandaloneWindow: opensStandalone,
                now: Date()
            )
            if effect.cancelledPendingReopen {
                self.pendingReopenTask?.cancel()
                self.pendingReopenTask = nil
            }
            if effect.shouldDismissMainWindow {
                self.chatPanel?.orderOut(nil)
            }
            if opensStandalone {
                self.openWindow(for: botId)
            } else {
                self.appState.focusConversation(for: botId)
                self.presentChatPanel(captureContext: false, activateKeyboard: true)
            }
        }

        observeHotKeys()
        setupSelectionPopup()
        // 统一管理应用内窗口快捷键（accessory App 无系统主菜单栏，补齐 ⌘, / ⌘W / ⌘Q / ⌘K / ⌘L / ⌘. / ⌘1–9 / ⌃Tab 等）
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, !self.appState.isRecordingHotKey else { return event }
            return self.handleAppShortcut(event) ? nil : event
        }

        // 首次启动（还没有 Bot）：主动打开主窗口展示引导页
        if appState.needsOnboarding {
            NSApp.activate()
            presentChatPanel(captureContext: false, activateKeyboard: false)
        }

        if ProcessInfo.processInfo.environment["LULUBOT_DEBUG_UI"] == "1" {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name("com.maskzh.LuluBot.debugRoute"),
                object: nil,
                queue: .main
            ) { [weak self] note in
                let route = note.object as? String ?? ""
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch route {
                    case "chat": self.toggleQuickEntry(forceShow: true)
                    case "quit": self.retreatToMenuBar()
                    case "quit-completely": self.quitCompletely()
                    // 验收深色 / 浅色外观（不改系统设置）
                    case "appearance-dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                    case "appearance-light": NSApp.appearance = NSAppearance(named: .aqua)
                    case "more":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.moreMenuToggleRevision += 1
                    case "mention":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.draftPrompt = "@"
                    case "add-menu":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.addMenuToggleRevision += 1
                    case "shortcuts":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.shortcutsToggleRevision += 1
                    case "demo-pills":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.setDraftPlainText("帮我看下", for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .screenshot, title: "框选截图", symbol: "crop", detail: "示例截图"), for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .calendar, title: "日历", symbol: "calendar", detail: "查询、创建或修改日历日程", referenceName: "日历"), for: self.appState.selectedBot?.id)
                        self.appState.insertInlineToken(InlineToken(kind: .memory, title: "记忆", symbol: "brain", detail: "检索或写入 Bot 长期记忆", referenceName: "记忆"), for: self.appState.selectedBot?.id)
                        self.appState.appendTextTrigger("里的重点", for: self.appState.selectedBot?.id)
                    case "bot":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.botInfoToggleRevision += 1
                    case "settings-general": self.showSettings(section: .general)
                    case "settings-capabilities": self.showSettings(section: .capabilities)
                    case "settings-agents": self.showSettings(section: .agents)
                    case "settings-server": self.showSettings(section: .server)
                    case let r where r.hasPrefix("select-"):
                        self.appState.selectedBotId = self.appState.bots.first { $0.name == r.dropFirst(7) }?.id
                    case let r where r.hasPrefix("draft-"):
                        self.appState.draftPrompt = String(r.dropFirst(6))
                    case "send": self.appState.dispatchDraft()
                    case let r where r.hasPrefix("new-"):
                        if let agent = self.appState.agents.first(where: { $0.id == r.dropFirst(4) }) {
                            self.appState.createBot(agent: agent)
                        }
                    case let r where r.hasPrefix("onboard-"):
                        if let agent = self.appState.agents.first(where: { $0.id == r.dropFirst(8) }) {
                            self.appState.createLead(agent: agent)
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
                    // 验收键盘导航：向当前 key 窗口投递 Tab / Shift-Tab（无需辅助功能权限）
                    case "tab", "backtab":
                        guard let window = NSApp.keyWindow else { break }
                        for down in [true, false] {
                            if let event = NSEvent.keyEvent(
                                with: down ? .keyDown : .keyUp, location: .zero,
                                modifierFlags: route == "tab" ? [] : .shift, timestamp: ProcessInfo.processInfo.systemUptime,
                                windowNumber: window.windowNumber, context: nil,
                                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48
                            ) { NSApp.sendEvent(event) }
                        }
                    // 性能验收：自动滚动对话并统计帧率 / 展开全部历史轮次
                    case let r where r.hasPrefix("autowheel-"):
                        ScrollBenchmark.run(in: self.chatPanel, tag: String(r.dropFirst(10)), usesWheel: true)
                    case let r where r.hasPrefix("autoscroll-"):
                        ScrollBenchmark.run(in: self.chatPanel, tag: String(r.dropFirst(11)))
                    case "load-all":
                        NotificationCenter.default.post(name: .debugLoadAllTurns, object: nil)
                    // 验收滚动位置：重读任务记录（模拟新消息到达）/ 导出当前滚动位置
                    case "reload-tasks":
                        self.appState.send(.reload)
                    case let r where r.hasPrefix("wheel-"):
                        ScrollBenchmark.wheel(in: self.chatPanel, deltaY: Int32(r.dropFirst(6)) ?? 0)
                    case let r where r.hasPrefix("scroll-frac-"):
                        ScrollBenchmark.scroll(in: self.chatPanel, toFraction: Double(r.dropFirst(12)) ?? 0)
                    case let r where r.hasPrefix("scroll-state-"):
                        ScrollBenchmark.dumpState(in: self.chatPanel, tag: String(r.dropFirst(13)))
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
        guard let dir = ProcessInfo.processInfo.environment["LULUBOT_SNAPSHOT_DIR"] else { return }
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(tag)-\(index).png")
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
        }
    }

    // MARK: - 主应用与菜单栏应用的退出

    /// 菜单栏「退出」：彻底退出，连同 herdr-core 中的 Bot 一起停止
    func quitCompletely() {
        guard !allowTermination else { return }
        allowTermination = true
        // 等 server 停止后再退出；远程时只断开
        Task { @MainActor in
            if appState.isRemote {
                appState.client.stop()
            } else {
                await appState.client.shutdownServer()
            }
            NSApp.terminate(nil)
        }
    }

    /// 程序坞「退出」只收起窗口回到菜单栏常驻；外部退出（如 Homebrew 升级 quit）与系统关机则正常结束主应用进程，不动后台 server 与 herdr-core
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let context = Self.currentQuitEventContext()
        switch AppTerminationPolicy.decide(
            allowTermination: allowTermination,
            senderBundleID: context.senderBundleID,
            quitReason: context.quitReason
        ) {
        case .retreatToMenuBar:
            retreatToMenuBar()
            return .terminateCancel
        case .terminateNow:
            return .terminateNow
        }
    }

    /// 读取当前 AppleEvent 的发送方 Bundle ID 与退出原因（`kAEQuitReason`）
    private static func currentQuitEventContext() -> (senderBundleID: String?, quitReason: UInt32?) {
        guard let event = NSAppleEventManager.shared().currentAppleEvent else {
            return (nil, nil)
        }
        let senderPID = event.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
        let senderBundleID = senderPID.flatMap { pid in
            pid > 0 ? NSRunningApplication(processIdentifier: pid)?.bundleIdentifier : nil
        }
        let quitReason = event.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
        return (senderBundleID, quitReason)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.unregister()
        menuBarHelperProcess?.terminate()
        menuBarHelperProcess = nil
    }

    // MARK: - 独立菜单栏 Helper（纯 .accessory，确保全屏 Space 可展开；开发态回退进程内 StatusBarController）

    private func setupMenuBar() {
        let helperBin = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/LuluBotMenuBar.app/Contents/MacOS/lulubot-menubar")
        guard FileManager.default.isExecutableFile(atPath: helperBin.path) else {
            statusBarController = StatusBarController(
                state: appState,
                onOpenChat: { [weak self] in self?.toggleQuickEntry(forceShow: true) },
                onOpenConversation: { [weak self] id in
                    guard let self, self.appState.target(for: id) != nil else { return }
                    self.openWindow(for: id)
                },
                onOpenSettings: { [weak self] in self?.showSettings() },
                onQuit: { [weak self] in self?.quitCompletely() }
            )
            return
        }

        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(MenuBarIPC.actionNotificationName),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let payload = note.object as? String ?? ""
            Task { @MainActor [weak self] in
                guard let self, let action = MenuBarIPC.Action(rawPayload: payload) else { return }
                switch action {
                case .openChat:
                    self.toggleQuickEntry(forceShow: true)
                case .openBot(let id):
                    if self.appState.target(for: id) != nil {
                        self.openWindow(for: id)
                    }
                case .openSettings:
                    self.showSettings()
                case .quitCompletely:
                    self.quitCompletely()
                }
            }
        }

        let proc = Process()
        proc.executableURL = helperBin
        proc.arguments = ["--parent-pid", "\(getpid())"]
        try? proc.run()
        menuBarHelperProcess = proc
        observeMenuBarHelperState()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.menuBarInitialSyncDelay)
            guard let self else { return }
            self.pushMenuBarState(self.appState.menuBarStatePayload())
        }
    }

    private func observeMenuBarHelperState() {
        withObservationTracking {
            let payload = appState.menuBarStatePayload()
            let _ = appState.featureSettings.language
            let _ = appState.quickEntryHotKey
            if lastReportedMenuBarPayload != payload {
                lastReportedMenuBarPayload = payload
                pushMenuBarState(payload)
            }
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeMenuBarHelperState() }
        }
    }

    private func pushMenuBarState(_ payload: MenuBarIPC.StatePayload) {
        guard let encoded = MenuBarIPC.encodeState(payload) else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name(MenuBarIPC.stateNotificationName),
            object: encoded,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// 计算当前真正位于前台聚焦窗口中的会话 ID（主窗口选中会话或独立 Bot/群聊窗口；临时浮层与系统 QuickLook 面板不打断宿主会话焦点）
    private func currentFocusedConversationId() -> String? {
        guard NSApp.isActive, let keyWindow = NSApp.keyWindow else { return nil }
        let resolvedWindow: NSWindow? = {
            if let parent = keyWindow.parent {
                return parent
            }
            if QLPreviewPanel.sharedPreviewPanelExists(), keyWindow === QLPreviewPanel.shared() {
                return NSApp.mainWindow
            }
            return keyWindow
        }()
        guard let window = resolvedWindow else { return nil }
        if let standaloneId = botPanels.first(where: { $0.value === window })?.key {
            return standaloneId
        }
        if window === chatPanel {
            return appState.selectedTarget?.id
        }
        return nil
    }

    private func syncFocusedConversation() {
        let next = currentFocusedConversationId()
        if appState.focusedConversationId != next {
            appState.focusedConversationId = next
        }
    }

    private func setupFocusTracking() {
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.willCloseNotification
        ]
        for name in names {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncFocusedConversation()
                }
            }
        }
    }

    private func observeSelectedTargetForFocus() {
        withObservationTracking {
            _ = appState.selectedTarget?.id
            syncFocusedConversation()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSelectedTargetForFocus() }
        }
    }

    /// 将总未读数实时同步到 macOS Dock 图标数字角标
    private func observeDockBadge() {
        withObservationTracking {
            let total = appState.totalUnreadCount
            NSApp.dockTile.badgeLabel = total > 0 ? "\(total)" : nil
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDockBadge() }
        }
    }

    /// 当前是否存在任何可见窗口（主窗口、设置窗口或任意 Bot 独立窗口）
    private var hasAnyVisibleWindow: Bool {
        if chatPanel?.isVisible == true { return true }
        if settingsWindow.window?.isVisible == true { return true }
        return botPanels.values.contains(where: \.isVisible)
    }

    private func cancelPendingReopen() {
        reopenCoordinator.cancelPendingReopen()
        pendingReopenTask?.cancel()
        pendingReopenTask = nil
    }

    /// 点程序坞图标且没有可见窗口时打开主窗口；延迟极短窗口以避开点击系统通知触发的同步 reopen 竞态
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        let decision = reopenCoordinator.handleReopen(
            hasVisibleWindows: flag || hasAnyVisibleWindow,
            now: Date()
        )
        switch decision {
        case .ignore:
            return true
        case .deferMainWindow(let token, let delay):
            pendingReopenTask?.cancel()
            pendingReopenTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                self.pendingReopenTask = nil
                if self.reopenCoordinator.completeDeferredReopen(
                    token: token,
                    hasVisibleWindows: self.hasAnyVisibleWindow,
                    now: Date()
                ) {
                    self.presentChatPanel(captureContext: false, activateKeyboard: true)
                }
            }
            return true
        }
    }

    /// 打开主窗口或设置时作为常规应用出现在程序坞（鹿鹿不只是菜单栏应用）；Bot 独立窗口是轻量浮窗，不进程序坞
    private func enterDock() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
    }

    /// 退出主应用：收起所有窗口并离开程序坞，只留菜单栏
    private func retreatToMenuBar() {
        cancelPendingReopen()
        chatPanel?.orderOut(nil)
        botPanels.values.forEach { $0.orderOut(nil) }
        settingsWindow.close()
        NSApp.setActivationPolicy(.accessory)
    }

    /// 集中处理应用内所有窗口级快捷键（由 `KeyboardShortcutMatcher` 统一解析）
    private func handleAppShortcut(_ event: NSEvent) -> Bool {
        let window = event.window ?? NSApp.keyWindow
        let standaloneBotId = botPanels.first(where: { $0.value === window })?.key
        let scope: AppShortcutScope
        if window === chatPanel {
            scope = .mainChat
        } else if standaloneBotId != nil {
            scope = .standaloneBot
        } else if window === settingsWindow.window {
            scope = .settings
        } else {
            scope = .other
        }

        guard let action = KeyboardShortcutMatcher.appAction(for: event, scope: scope) else {
            return false
        }

        switch action {
        case .openSettings:
            showSettings()
            return true
        case .closeWindow:
            if window === chatPanel {
                chatPanel?.orderOut(nil)
                return true
            }
            if let standaloneBotId {
                botPanels[standaloneBotId]?.orderOut(nil)
                return true
            }
            if window === settingsWindow.window {
                settingsWindow.close()
                return true
            }
            window?.performClose(nil)
            return window != nil
        case .quitApp:
            retreatToMenuBar()
            return true
        case .toggleMoreMenu:
            if scope == .mainChat {
                appState.moreMenuToggleRevision += 1
                return true
            }
            if let standaloneBotId {
                appState.moreMenuToggleByBot[standaloneBotId, default: 0] += 1
                return true
            }
            return false
        case .toggleAddMenu:
            if scope == .mainChat {
                appState.addMenuToggleRevision += 1
                return true
            }
            if let standaloneBotId {
                appState.addMenuToggleByBot[standaloneBotId, default: 0] += 1
                return true
            }
            return false
        case .showShortcuts:
            if scope == .mainChat {
                appState.shortcutsToggleRevision += 1
                return true
            }
            if let standaloneBotId {
                appState.shortcutsToggleByBot[standaloneBotId, default: 0] += 1
                return true
            }
            return false
        case .togglePopoutWindow:
            guard let targetId = standaloneBotId ?? appState.selectedTarget?.id else { return false }
            if scope == .standaloneBot {
                appState.focusConversation(for: targetId)
                presentChatPanel(captureContext: false, activateKeyboard: true)
            } else {
                openWindow(for: targetId)
            }
            return true
        case .openInTerminal:
            guard let targetBot = activeBot(for: standaloneBotId) else { return false }
            appState.openAttachInTerminal(for: targetBot)
            return true
        case .openInRex:
            guard let targetBot = activeBot(for: standaloneBotId) else { return false }
            appState.openInRex(for: targetBot)
            return true
        case .newTopic:
            guard let targetBot = activeBot(for: standaloneBotId) else { return false }
            appState.resetBotContext(targetBot)
            return true
        case .toggleWindowPin:
            guard let standaloneBotId else { return false }
            toggleStandalonePin(for: standaloneBotId)
            return true
        case .focusComposer:
            let targetBotId = standaloneBotId ?? appState.selectedTarget?.id
            appState.bumpFocus(for: targetBotId)
            return true
        case .stopRunningTask:
            guard let targetBotId = standaloneBotId ?? appState.selectedTarget?.id,
                  let pending = appState.tasks(for: targetBotId).last(where: { $0.status.isPending }) else {
                return false
            }
            if pending.groupId != nil { appState.stopConversation(targetBotId) } else { appState.cancelTask(pending) }
            return true
        case .selectBotIndex(let index):
            let targets = appState.railTargets
            guard targets.indices.contains(index) else { return false }
            appState.focusConversation(for: targets[index].id)
            return true
        case .selectPreviousBot:
            return cycleSelectedBot(delta: -1)
        case .selectNextBot:
            return cycleSelectedBot(delta: 1)
        case .selectSettingsTab(let index):
            let sections = SettingsSection.allCases
            guard sections.indices.contains(index) else { return false }
            settingsNav.selection = sections[index]
            return true
        case .increaseFontSize:
            appState.setChatFontSize(appState.featureSettings.chatFontSize.increased)
            return true
        case .decreaseFontSize:
            appState.setChatFontSize(appState.featureSettings.chatFontSize.decreased)
            return true
        case .resetFontSize:
            appState.setChatFontSize(.medium)
            return true
        }
    }

    /// 终端、Rex、新话题等只对 Bot 有效：独立窗口取窗口的 Bot，主窗口取当前选中的 Bot（打开群聊时为空）
    private func activeBot(for standaloneBotId: String?) -> Bot? {
        if let standaloneBotId {
            return appState.bots.first { $0.id == standaloneBotId }
        }
        return appState.selectedTarget?.bot
    }

    private func cycleSelectedBot(delta: Int) -> Bool {
        let targets = appState.railTargets
        guard targets.count > 1 else { return false }
        let currentIndex = targets.firstIndex(where: { $0.id == appState.selectedTarget?.id }) ?? 0
        let nextIndex = (currentIndex + delta + targets.count) % targets.count
        appState.focusConversation(for: targets[nextIndex].id)
        return true
    }

    /// 处理 lulu:// 与 lulubot:// URL Scheme（如 lulu://open、lulu://settings、lulu://chat?bot=Claude&prompt=...&send=1）
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "lulu" || url.scheme?.lowercased() == "lulubot" {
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
            case "server": .server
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
        enterDock()
        if let section { settingsNav.selection = section }
        appState.permissions.refresh()
        settingsWindow.show(
            title: L("设置", "Settings"),
            rootView: SettingsView(state: appState, navState: settingsNav)
        )
        // 从全屏 Space 唤起时显式激活应用，触发系统切回桌面 Space 并置前设置窗口
        NSRunningApplication.current.activate(options: [.activateAllWindows])
    }

    private func closeStandalonePanel(for botId: String) {
        appState.setBotPinned(false, for: botId)
        NSWindow.removeFrame(usingName: Self.standaloneAutosaveName(for: botId))
        if let panel = botPanels.removeValue(forKey: botId) {
            panel.orderOut(nil)
        }
    }

    private func toggleStandalonePin(for botId: String) {
        let shouldPin = !appState.pinnedBotIds.contains(botId)
        appState.setBotPinned(shouldPin, for: botId)
        botPanels[botId]?.isPinned = shouldPin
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

    private struct RegisteredHotKeyEntry: Equatable {
        let targetId: String
        let combo: HotKeyCombo
    }

    /// 当前已注册的全部全局快捷键（主窗口 + 各 Bot 独立窗口），未变化时不重复注册
    private var registeredHotKeys: [RegisteredHotKeyEntry] = []

    /// 注册全部全局快捷键；设置变化、Bot 快捷键变更或录制快捷键时自动重新注册
    private func observeHotKeys() {
        withObservationTracking {
            registerHotKeys()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeHotKeys() }
        }
    }

    private func setupSelectionPopup() {
        selectionPopupController = SelectionPopupController(
            state: appState,
            onDirectSend: { [weak self] envelope, target in
                guard let self else { return }
                self.appState.dispatchSelectionDirectly(envelope, to: target)
                self.openWindow(for: target.id)
            },
            onCompose: { [weak self] envelope, target in
                guard let self else { return }
                self.appState.prepareSelectionForCompose(envelope, target: target)
                if let target {
                    self.openWindow(for: target.id)
                } else {
                    self.presentChatPanel(captureContext: false, activateKeyboard: true)
                }
            }
        )
        observeSelectionPopup()
    }

    private func observeSelectionPopup() {
        withObservationTracking {
            let active = appState.effectiveFeatures.selectionPopup.isActive && !appState.needsOnboarding
            selectionPopupController?.setEnabled(active)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSelectionPopup() }
        }
    }

    private func registerHotKeys() {
        // 录制期间暂停所有全局快捷键，避免按下当前组合时误触发唤起
        let wanted: [RegisteredHotKeyEntry]
        if appState.isRecordingHotKey {
            wanted = []
        } else {
            var entries: [RegisteredHotKeyEntry] = []
            if let mainCombo = appState.quickEntryHotKey {
                entries.append(RegisteredHotKeyEntry(targetId: "__main__", combo: mainCombo))
            }
            for bot in appState.bots {
                if let combo = bot.hotKey {
                    entries.append(RegisteredHotKeyEntry(targetId: bot.id, combo: combo))
                }
            }
            wanted = entries
        }

        guard wanted != registeredHotKeys else { return }
        registeredHotKeys = wanted

        let bindings: [(combo: HotKeyCombo, action: @MainActor () -> Void)] = wanted.map { entry in
            if entry.targetId == "__main__" {
                return (entry.combo, { [weak self] in self?.toggleQuickEntry(forceShow: false) })
            }
            let botId = entry.targetId
            return (entry.combo, { [weak self] in self?.toggleStandaloneBotWindow(for: botId) })
        }

        let failed = hotKeyManager.replaceAll(bindings)
        if !appState.isRecordingHotKey {
            appState.unavailableHotKeys = Set(failed)
        }
    }

    /// 按下单个 Bot 专属全局快捷键时：已聚焦则隐藏，否则打开/前置该 Bot 独立窗口
    func toggleStandaloneBotWindow(for botId: String) {
        if let panel = botPanels[botId], panel.isVisible, panel.isKeyWindow {
            panel.orderOut(nil)
            return
        }
        guard let bot = appState.bots.first(where: { $0.id == botId }) else { return }
        openBotWindow(bot)
    }

    /// 菜单栏点击某个 Bot 时直接打开其独立窗口
    func openBotConversation(_ bot: Bot) {
        openBotWindow(bot)
    }

    func openBotWindow(_ bot: Bot) {
        openWindow(for: bot.id)
    }

    /// 打开或聚焦指定会话（Bot 或群聊）的独立聊天窗口（无左侧栏，独立草稿与上下文）
    func openWindow(for botId: String) {
        let panel: FloatingPanel
        if let existing = botPanels[botId] {
            panel = existing
        } else {
            let created = makeStandaloneBotPanel(for: botId)
            botPanels[botId] = created
            panel = created
        }

        let visibleStandaloneCount = botPanels.values.filter(\.isVisible).count
        if !panel.isVisible {
            panel.orderFrontCentered(cascadeIndex: visibleStandaloneCount + 1)
        } else {
            panel.orderFrontRegardless()
        }
        appState.notifications.clearNotifications(for: botId)
        appState.bumpFocus(for: botId)
        NSApp.activate()
        panel.makeKey()
    }

    private func makeStandaloneBotPanel(for botId: String) -> FloatingPanel {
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
                onTogglePin: { [weak self] in self?.toggleStandalonePin(for: botId) },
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
            toolbarIdentifier: "LuluBotStandalone-\(botId)",
            frameAutosaveName: Self.standaloneAutosaveName(for: botId),
            initialSize: FloatingPanel.standaloneDefaultSize,
            minSize: FloatingPanel.standaloneMinSize,
            allowsFullScreenSpace: true
        )
        panel.isPinned = appState.pinnedBotIds.contains(botId)
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    private func presentChatPanel(captureContext: Bool, activateKeyboard: Bool) {
        cancelPendingReopen()
        enterDock()
        let panel = chatPanel ?? makeChatPanel()
        chatPanel = panel

        // 先让窗口进入可见状态，再激活主应用（配合 Helper 的 yieldActivation），使系统从全屏 Space 切回主窗口所在桌面 Space
        if !panel.isVisible {
            panel.orderFrontCentered()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        if let activeBotId = appState.selectedTarget?.id {
            appState.notifications.clearNotifications(for: activeBotId)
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
        let panel = FloatingPanel(
            rootView: QuickEntryView(
                state: appState,
                onDismiss: { [weak self] in self?.chatPanel?.orderOut(nil) },
                onOpenWindow: { [weak self] target in self?.openWindow(for: target.id) },
                onBotDeleted: { [weak self] deletedId in self?.closeStandalonePanel(for: deletedId) },
                onOpenSettings: { [weak self] in self?.showSettings() },
                onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
                onRegionScreenshot: { [weak self] in
                    guard let self else { return }
                    let botId = self.appState.selectedTarget?.id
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
            ),
            frameAutosaveName: Self.mainPanelAutosaveName,
            allowsFullScreenSpace: false
        )
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    // MARK: - macOS Services 接收入口

    @objc func sendTextToLuluBot(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        appState.prepareContextFromService(selectedText: pboard.string(forType: .string), filePaths: [])
        presentChatPanel(captureContext: false, activateKeyboard: true)
    }

    @objc func sendFilesToLuluBot(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentChatPanel(captureContext: false, activateKeyboard: true)
    }
}
