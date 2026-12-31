import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLookUI
import SwiftUI

/// 自定义 NSApplication：AppKit 在非激活态窗口（如 `.nonactivatingPanel` 独立窗口）呈现 Sheet 时会自动请求用户注意导致程序坞跳动，这里统一拦截；
/// 提醒仅走系统通知、Dock 角标与菜单栏图标。
@objc(LuluBotApplication)
final class LuluBotApplication: NSApplication {
    override func requestUserAttention(_ requestType: NSApplication.RequestUserAttentionType) -> Int {
        0
    }
}

/// 原生 AppKit 应用入口：由 `AppMainMenu` 接管标准系统主菜单栏
@main
@MainActor
enum LuluBotEntryPoint {
    static func main() {
        // 进程启动时立即清理宿主 Agent / Herdr 注入的环境变量，避免传导给下游进程
        ProcessEnvironmentSanitizer.sanitizeCurrentProcess()
        let app = LuluBotApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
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
    private var chatWindow: MainChatWindow?
    /// 各会话的独立聊天窗口（键为 `ConversationRef.compositeKey`，按跨服会话复用）
    private var botPanels: [String: FloatingPanel] = [:]
    /// 各项目的独立两栏窗口（键为 `ProjectHomeRef.compositeKey`，面板与窗口状态复用）
    private var projectPanels: [String: (panel: FloatingPanel, state: ProjectWindowState)] = [:]
    private let settingsNav = SettingsNavigationState()
    /// 协调系统通知点击与 `applicationShouldHandleReopen` 竞态，防止跳转独立窗口时误弹主窗口
    private var reopenCoordinator = ReopenNotificationCoordinator()
    private var pendingReopenTask: Task<Void, Never>?

    private static let mainPanelAutosaveName = "LuluBotMainPanelFrame"
    private static let settingsWindowAutosaveName = "LuluBotSettingsWindowFrame"
    private static func standaloneAutosaveName(for ref: ConversationRef) -> String {
        "LuluBotStandaloneFrame-\(ref.compositeKey)"
    }
    private static func projectWindowAutosaveName(for projectRef: ProjectHomeRef) -> String {
        "LuluBotProjectWindowFrame-\(projectRef.compositeKey)"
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
        MarkdownImageRendering.onOpen = { url, _, artifactURL, serverId, remoteFiles in
            if let artifactURL, let serverId {
                Task { @MainActor in
                    guard let localURL = await ArtifactMediaCache.localURL(for: artifactURL, serverId: serverId) else { return }
                    QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
                }
                return
            }
            QuickLookPresenter.shared.preview(url: url, remoteFiles: remoteFiles)
        }
        // 按视图环境中的连接隔离读取头像：读到 RemoteFiles.revision 让远程头像下载完成后重新渲染
        BotAvatarImages.loadForFiles = { [weak self] path, remoteFiles, _ in
            guard let self else { return nil }
            _ = remoteFiles.revision
            return AvatarImageCache.image(at: path, remoteFiles: remoteFiles).map(Image.init(nsImage:))
        }
        BotAvatarImages.load = { [weak self] path, _ in
            guard let self else { return nil }
            let remoteFiles = self.appState.localConnection.session.remoteFiles
            return AvatarImageCache.image(at: path, remoteFiles: remoteFiles).map(Image.init(nsImage:))
        }
        NSApp.setActivationPolicy(.accessory)
        observeMainMenu()
        setupMenuBar()
        // 系统关机 / 注销时允许直接退出
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.allowTermination = true }
        }
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        // 焦点感知：用户正在前台查看该会话窗口时抑制重复横幅通知
        appState.notifications.isBotConversationFocused = { [weak self] ref in
            self?.currentFocusedConversation() == ref
        }
        setupFocusTracking()
        observeDockBadge()
        observeSelectedTargetForFocus()
        // 点击系统通知：统一走 openConversationTarget（按「默认打开窗口」偏好与对应独立窗口可见态决策）
        appState.notifications.onOpenBotFromNotification = { [weak self] ref in
            guard let self else { return }
            self.appState.notifications.clearNotifications(for: ref)
            self.openConversationTarget(ref, fromNotification: true)
        }

        observeHotKeys()
        setupSelectionPopup()
        // 统一管理应用内窗口快捷键（accessory App 无系统主菜单栏，补齐 ⌘, / ⌘W / ⌘Q / ⌘K / ⌘L / ⌘. / ⌘1–3 / ⌘F / ⌃Tab 等）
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
                    // 验收三支柱侧栏：切换入口与全局搜索
                    case "section-chats", "section-projects", "section-artifacts":
                        self.toggleQuickEntry(forceShow: true)
                        let section: MainSection = switch route {
                        case "section-projects": .projects
                        case "section-artifacts": .artifacts
                        default: .chats
                        }
                        self.appState.selectSection(section)
                    case let r where r.hasPrefix("search-"):
                        self.toggleQuickEntry(forceShow: true)
                        let raw = String(r.dropFirst(7))
                        self.appState.homeSearch.query = raw.removingPercentEncoding ?? raw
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
                        let ref = self.appState.selectedConversationRef
                        self.appState.setDraftPlainText("帮我看下", for: ref)
                        self.appState.insertInlineToken(InlineToken(kind: .screenshot, title: "框选截图", symbol: "crop", detail: "示例截图"), for: ref)
                        self.appState.insertInlineToken(InlineToken(kind: .calendar, title: "日历", symbol: "calendar", detail: "查询、创建或修改日历日程", referenceName: "日历"), for: ref)
                        self.appState.insertInlineToken(InlineToken(kind: .memory, title: "记忆", symbol: "brain", detail: "检索或写入 Bot 长期记忆", referenceName: "记忆"), for: ref)
                        self.appState.appendTextTrigger("里的重点", for: ref)
                    case "bot":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.botInfoToggleRevision += 1
                    case "new-project":
                        self.toggleQuickEntry(forceShow: true)
                        self.appState.selectSection(.projects)
                        self.appState.newProjectToggleRevision += 1
                    case "settings-general": self.showSettings(section: .general)
                    case "settings-capabilities": self.showSettings(section: .capabilities)
                    case "settings-agents": self.showSettings(section: .agents)
                    case "settings-server", "settings-servers": self.showSettings(section: .server)
                    case let r where r.hasPrefix("select-"):
                        if let item = self.appState.sortedConversationItems.first(where: { $0.target.name == r.dropFirst(7) }) {
                            self.appState.selectConversation(item.ref)
                        }
                    case let r where r.hasPrefix("draft-"):
                        self.appState.draftPrompt = String(r.dropFirst(6))
                    case "send":
                        if let item = self.appState.selectedConversationItem {
                            self.appState.dispatchDraft(for: item.target, connection: item.connection)
                        }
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
                        if parts.count == 2, let window = self.chatWindow {
                            window.setFrame(NSRect(x: window.frame.minX, y: window.frame.maxY - parts[1], width: parts[0], height: parts[1]), display: true)
                        }
                    // 验收项目独立两栏窗口：standalone-project 或 standalone-project-<项目名>
                    case let r where r.hasPrefix("standalone-project"):
                        let suffix = String(r.dropFirst("standalone-project".count))
                        let name = suffix.hasPrefix("-") ? String(suffix.dropFirst()) : ""
                        let active = self.appState.filteredActiveProjectItems
                        let archived = self.appState.filteredArchivedProjectItems
                        let item = active.first(where: { name.isEmpty || $0.project.name == name })
                        let archivedItem = archived.first(where: { !name.isEmpty && $0.project.name == name })
                        if let item {
                            self.openProjectWindow(for: ProjectHomeRef(serverId: item.connection.id, projectId: item.project.id))
                        } else if let archivedItem {
                            self.openProjectWindow(for: ProjectHomeRef(serverId: archivedItem.connection.id, projectId: archivedItem.project.id))
                        }
                    // 验收项目独立窗口新建草稿：为当前 key / 最前项目独立窗口开启草稿会话
                    case "project-window-draft":
                        self.startProjectDraftInFrontProjectWindow()
                    case let r where r.hasPrefix("standalone-"):
                        let name = String(r.dropFirst(11))
                        if let item = self.appState.sortedConversationItems.first(where: { $0.target.name == name }) {
                            self.openWindow(for: item.ref)
                        } else if let ref = self.appState.selectedConversationRef {
                            self.openWindow(for: ref)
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
                        ScrollBenchmark.run(in: self.chatWindow, tag: String(r.dropFirst(10)), usesWheel: true)
                    case let r where r.hasPrefix("autoscroll-"):
                        ScrollBenchmark.run(in: self.chatWindow, tag: String(r.dropFirst(11)))
                    case "load-all":
                        NotificationCenter.default.post(name: .debugLoadAllTurns, object: nil)
                    // 验收滚动位置：重读任务记录（模拟新消息到达）/ 导出当前滚动位置
                    case "reload-tasks":
                        self.appState.send(.reload)
                    case let r where r.hasPrefix("wheel-"):
                        ScrollBenchmark.wheel(in: self.chatWindow, deltaY: Int32(r.dropFirst(6)) ?? 0)
                    case let r where r.hasPrefix("scroll-frac-"):
                        ScrollBenchmark.scroll(in: self.chatWindow, toFraction: Double(r.dropFirst(12)) ?? 0)
                    case let r where r.hasPrefix("scroll-state-"):
                        ScrollBenchmark.dumpState(in: self.chatWindow, tag: String(r.dropFirst(13)))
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
        // 等本机 server 停止并断开全部远程连接后再退出
        Task { @MainActor in
            await appState.shutdownForQuit()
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
        for connection in appState.pool.connections {
            connection.session.drafts.flushPersistence()
        }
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
                onOpenConversation: { [weak self] ref in
                    self?.openConversationTarget(ref)
                },
                onOpenProject: { [weak self] projectRef in
                    self?.openProjectTarget(projectRef)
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
                case .openConversation(let serverId, let id):
                    self.openConversationTarget(ConversationRef(serverId: serverId, conversationId: id))
                case .openProject(let serverId, let id):
                    self.openProjectTarget(ProjectHomeRef(serverId: serverId, projectId: id))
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
            let _ = appState.clientPreferences.language
            let _ = appState.clientPreferences.notificationOpensIn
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

    /// 计算当前真正位于前台聚焦窗口中的会话引用（主窗口选中会话或独立会话窗口；临时浮层与系统 QuickLook 面板不打断宿主会话焦点）
    private func currentFocusedConversation() -> ConversationRef? {
        guard NSApp.isActive, let keyWindow = NSApp.keyWindow else { return nil }
        let resolvedWindow: NSWindow? = {
            if QLPreviewPanel.sharedPreviewPanelExists(), keyWindow === QLPreviewPanel.shared() {
                return NSApp.mainWindow
            }
            // 原生 Sheet 的 parent 为空、宿主在 sheetParent 上，沿两条链路向上解析到宿主窗口
            var window: NSWindow? = keyWindow
            while let current = window, let host = current.sheetParent ?? current.parent {
                window = host
            }
            return window
        }()
        guard let window = resolvedWindow else { return nil }
        if let standaloneKey = botPanels.first(where: { $0.value === window })?.key {
            return ConversationRef(rawValue: standaloneKey)
        }
        if let project = projectPanels.first(where: { $0.value.panel === window }) {
            return project.value.state.selectedConversationRef
        }
        if window === chatWindow {
            return appState.selectedConversationRef
        }
        return nil
    }

    private func syncFocusedConversation() {
        let next = currentFocusedConversation()
        appState.updatePresence(isActive: NSApp.isActive, focusedConversation: next)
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
            _ = appState.selectedConversationRef
            _ = appState.projectWindowSelectionRevision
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

    /// 当前是否存在任何可见窗口（主窗口、设置窗口、Bot 独立窗口或项目独立窗口）
    private var hasAnyVisibleWindow: Bool {
        if chatWindow?.isVisible == true { return true }
        if settingsWindow.window?.isVisible == true { return true }
        if botPanels.values.contains(where: \.isVisible) { return true }
        return projectPanels.values.contains(where: { $0.panel.isVisible })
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
        chatWindow?.close()
        botPanels.values.forEach { $0.orderOut(nil) }
        projectPanels.values.forEach { $0.panel.orderOut(nil) }
        settingsWindow.close()
        NSApp.setActivationPolicy(.accessory)
    }

    /// 集中处理应用内所有窗口级快捷键（由 `KeyboardShortcutMatcher` 统一解析）
    private func handleAppShortcut(_ event: NSEvent) -> Bool {
        let window = event.window ?? NSApp.keyWindow
        let scope = shortcutScope(for: window)
        guard let action = KeyboardShortcutMatcher.appAction(for: event, scope: scope) else {
            return false
        }
        return performShortcut(action, window: window, scope: scope)
    }

    /// 按聚焦窗口与主窗口目的地推导精确快捷键作用域
    private func shortcutScope(for window: NSWindow?) -> AppShortcutScope {
        guard let window else { return .other }
        if window === chatWindow {
            switch appState.mainDestination {
            case .conversation: return .mainChat
            case .projectsEmpty: return .mainProjectsEmpty
            case .artifacts: return .mainArtifacts
            }
        }
        if botPanels.contains(where: { $0.value === window }) { return .standaloneBot }
        if projectPanels.contains(where: { $0.value.panel === window }) { return .standaloneProject }
        if window === ArtifactWebWindowController.shared.activeWindow { return .artifactWeb }
        if window === settingsWindow.window { return .settings }
        return .other
    }

    /// 写入窗口级快捷键触发计数：主窗口用全局修订号，独立窗口按窗口隔离键写入字典
    private func bumpWindowToggle(
        main: ReferenceWritableKeyPath<AppState, Int>,
        byBot: ReferenceWritableKeyPath<AppState, [String: Int]>,
        scope: AppShortcutScope,
        windowToggleKey: String?
    ) -> Bool {
        if KeyboardShortcutMatcher.isMainWindowScope(scope) {
            appState[keyPath: main] += 1
            return true
        }
        guard let windowToggleKey else { return false }
        appState[keyPath: byBot][windowToggleKey, default: 0] += 1
        return true
    }

    /// 主菜单栏与窗口快捷键共用的执行入口
    private func performShortcut(_ action: AppShortcutAction, window: NSWindow?, scope: AppShortcutScope) -> Bool {
        let standaloneKey = botPanels.first(where: { $0.value === window })?.key
        let standaloneRef = standaloneKey.flatMap { ConversationRef(rawValue: $0) }
        let projectKey = projectPanels.first(where: { $0.value.panel === window })?.key
        let projectWindowState = projectKey.flatMap { projectPanels[$0]?.state }
        let windowToggleKey = standaloneKey ?? projectWindowState?.windowKey

        switch action {
        case .openSettings:
            showSettings()
            return true
        case .closeWindow:
            if window === chatWindow {
                chatWindow?.performClose(nil)
                return true
            }
            if let standaloneKey {
                botPanels[standaloneKey]?.orderOut(nil)
                return true
            }
            if let projectKey {
                closeProjectPanel(for: projectKey)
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
            return bumpWindowToggle(
                main: \.moreMenuToggleRevision,
                byBot: \.moreMenuToggleByBot,
                scope: scope,
                windowToggleKey: windowToggleKey
            )
        case .toggleAddMenu:
            return bumpWindowToggle(
                main: \.addMenuToggleRevision,
                byBot: \.addMenuToggleByBot,
                scope: scope,
                windowToggleKey: windowToggleKey
            )
        case .showShortcuts:
            return bumpWindowToggle(
                main: \.shortcutsToggleRevision,
                byBot: \.shortcutsToggleByBot,
                scope: scope,
                windowToggleKey: windowToggleKey
            )
        case .toggleBotInfo:
            return bumpWindowToggle(
                main: \.botInfoToggleRevision,
                byBot: \.botInfoToggleByBot,
                scope: scope,
                windowToggleKey: windowToggleKey
            )
        case .renameCurrentThread:
            return bumpWindowToggle(
                main: \.renameThreadToggleRevision,
                byBot: \.renameThreadToggleByBot,
                scope: scope,
                windowToggleKey: windowToggleKey
            )
        case .completeProjectThread:
            let targetRef = projectWindowState?.selectedConversationRef
                ?? (scope == .mainChat ? appState.selectedConversationRef : nil)
            guard let targetRef,
                  let target = appState.target(for: targetRef),
                  let connection = appState.connection(for: targetRef),
                  ProjectThreadCompletion.canComplete(target.thread, on: connection) else { return false }
            ProjectThreadCompletion.complete(target.thread, on: connection)
            return true
        case .newProject:
            if appState.filteredConnections.count != 1 {
                appState.selectSection(.projects)
            }
            appState.newProjectToggleRevision += 1
            return true
        case .newBot:
            if appState.mainNavigation.section == .artifacts {
                appState.selectSection(.chats)
            }
            appState.newBotToggleRevision += 1
            return true
        case .reloadArtifactWeb:
            ArtifactWebWindowController.shared.reload()
            return true
        case .togglePopoutWindow:
            if let projectWindowState {
                focusProjectInMainWindow(projectWindowState.projectRef, conversationRef: projectWindowState.selectedConversationRef)
                return true
            }
            if scope == .standaloneBot, let standaloneRef {
                appState.focusConversation(for: standaloneRef)
                presentChatPanel(captureContext: false, activateKeyboard: true)
                return true
            }
            // 主窗口位于项目入口（项目空态或项目会话）时打开项目独立窗口；否则打开 Bot 独立窗口
            if scope == .mainChat || scope == .mainProjectsEmpty, let home = appState.mainProjectHome {
                let conversationRef = appState.selectedConversationRef.flatMap { candidate -> ConversationRef? in
                    appState.target(for: candidate)?.thread.projectId == home.projectId ? candidate : nil
                }
                openProjectWindow(for: home, conversationRef: conversationRef)
                return true
            }
            guard let targetRef = standaloneRef ?? appState.selectedConversationRef else { return false }
            openWindow(for: targetRef)
            return true
        case .openSessionTerminal:
            let targetRef = projectWindowState?.selectedConversationRef ?? standaloneRef ?? appState.selectedConversationRef
            guard let targetRef,
                  let target = appState.target(for: targetRef),
                  let connection = appState.connection(for: targetRef) else { return false }
            appState.sessionTerminalAction(
                forThreadId: targetRef.conversationId,
                owner: target.bot,
                connection: connection
            ).action()
            return true
        case .newTopic:
            // 仅单聊主会话可开启新话题：与「更多」菜单的显示边界保持一致
            if projectWindowState != nil { return false }
            if scope == .mainChat {
                guard case .conversation = appState.mainDestination else { return false }
            }
            guard let targetRef = standaloneRef ?? appState.selectedConversationRef,
                  let target = appState.target(for: targetRef),
                  target.thread.isDefault,
                  let connection = appState.connection(for: targetRef) else { return false }
            appState.resetBotContext(target.bot, on: connection)
            return true
        case .newThread:
            if let projectWindowState {
                guard let connection = appState.pool.connection(for: projectWindowState.projectRef.serverId),
                      let project = connection.session.mirror.project(id: projectWindowState.projectRef.projectId) else {
                    return false
                }
                appState.startProjectDraft(
                    projectId: project.id,
                    botId: project.leadBotId,
                    on: connection,
                    in: projectWindowState
                )
                return true
            }
            let targetRef = standaloneRef ?? appState.selectedConversationRef
            let connection = appState.connection(for: targetRef)
            // 主窗口位于项目入口（项目空态或项目会话）时 ⌘N 为当前项目新建懒创建草稿会话
            let isOnProjectHome = standaloneRef == nil && appState.mainProjectHome != nil
            let decision = connection?.session.mirror.newThreadShortcutDecision(
                threadId: targetRef?.conversationId,
                isOnProjectHome: isOnProjectHome
            ) ?? .denied
            switch decision {
            case .startProjectDraft:
                guard let home = appState.mainProjectHome,
                      let homeConnection = appState.pool.connection(for: home.serverId) else { return false }
                appState.startProjectDraft(projectId: home.projectId, botId: nil, on: homeConnection)
                return true
            case .startPrivateThread:
                guard let targetRef, let targetBot = appState.bot(for: targetRef) else { return false }
                appState.startNewThread(for: targetBot, from: targetRef.conversationId, on: connection)
                return true
            case .denied:
                return false
            }
        case .toggleWindowPin:
            if let projectKey {
                toggleProjectWindowPin(for: projectKey)
                return true
            }
            guard let standaloneRef else { return false }
            toggleStandalonePin(for: standaloneRef)
            return true
        case .focusComposer:
            if let projectWindowState {
                appState.bumpFocus(forWindowKey: projectWindowState.windowKey)
                return true
            }
            let targetRef = standaloneRef ?? appState.selectedConversationRef
            appState.bumpFocus(for: targetRef)
            return true
        case .stopRunningTask:
            let targetRef = projectWindowState?.selectedConversationRef ?? standaloneRef ?? appState.selectedConversationRef
            guard let targetRef,
                  let mirror = appState.connection(for: targetRef)?.session.mirror,
                  let pending = mirror.tasks(for: targetRef.conversationId).last(where: { $0.status.isPending }) else {
                return false
            }
            appState.cancelTask(pending, on: appState.connection(for: targetRef))
            return true
        case .focusSidebarSearch:
            appState.sidebarSearchFocusRevision += 1
            return true
        case .selectMainSection(let index):
            let sections = MainSection.allCases
            guard sections.indices.contains(index) else { return false }
            appState.selectSection(sections[index])
            return true
        case .selectProjectThreadIndex(let index):
            guard let projectWindowState,
                  let connection = appState.pool.connection(for: projectWindowState.projectRef.serverId) else { return false }
            let rows = connection.session.mirror.projectWindowRows(projectId: projectWindowState.projectRef.projectId)
            guard rows.indices.contains(index) else { return false }
            appState.selectProjectWindowThread(rows[index].id, in: projectWindowState, on: connection)
            return true
        case .selectPreviousBot:
            if let projectWindowState { return cycleSelectedProjectThread(projectWindowState, delta: -1) }
            return cycleSelectedBot(delta: -1)
        case .selectNextBot:
            if let projectWindowState { return cycleSelectedProjectThread(projectWindowState, delta: 1) }
            return cycleSelectedBot(delta: 1)
        case .selectSettingsTab(let index):
            let sections = SettingsSection.allCases
            guard sections.indices.contains(index) else { return false }
            settingsNav.selection = sections[index]
            return true
        case .increaseFontSize:
            appState.setChatFontSize(appState.clientPreferences.chatFontSize.increased)
            return true
        case .decreaseFontSize:
            appState.setChatFontSize(appState.clientPreferences.chatFontSize.decreased)
            return true
        case .resetFontSize:
            appState.setChatFontSize(.medium)
            return true
        }
    }

    private func cycleSelectedBot(delta: Int) -> Bool {
        // 主窗口位于项目入口时：在当前项目会话树的开放会话间循环切换
        if appState.mainNavigation.section == .projects {
            guard let home = appState.mainProjectHome,
                  let connection = appState.pool.connection(for: home.serverId) else { return false }
            return cycleProjectConversation(projectId: home.projectId, on: connection, delta: delta)
        }
        let items = appState.sortedConversationItems
        guard items.count > 1 else { return false }
        let currentIndex = items.firstIndex(where: { $0.ref == appState.selectedConversationRef }) ?? 0
        let nextIndex = (currentIndex + delta + items.count) % items.count
        appState.focusConversation(for: items[nextIndex].ref)
        return true
    }

    /// 在主窗口项目会话树的会话间循环切换（含未发送本地草稿，与 ⌘1–9 一致；当前未选中时跳到首条 / 末条）
    private func cycleProjectConversation(projectId: String, on connection: MacConnection, delta: Int) -> Bool {
        let ids = connection.session.mirror.projectWindowRows(projectId: projectId).map(\.id)
        guard !ids.isEmpty else { return false }
        let nextId: String
        if let currentId = appState.selectedConversationRef?.conversationId,
           let index = ids.firstIndex(of: currentId) {
            guard ids.count > 1 else { return false }
            nextId = ids[(index + delta + ids.count) % ids.count]
        } else {
            nextId = delta > 0 ? ids[0] : ids[ids.count - 1]
        }
        appState.selectConversation(ConversationRef(serverId: connection.id, conversationId: nextId))
        return true
    }

    /// 在项目独立窗口的会话间循环切换（含未发送本地草稿，与 ⌘1–9 一致；当前未选中时跳到首条 / 末条）
    private func cycleSelectedProjectThread(_ windowState: ProjectWindowState, delta: Int) -> Bool {
        guard let connection = appState.pool.connection(for: windowState.projectRef.serverId) else { return false }
        let ids = connection.session.mirror.projectWindowRows(projectId: windowState.projectRef.projectId).map(\.id)
        guard !ids.isEmpty else { return false }
        let nextId: String
        if let currentId = windowState.selectedThreadId, let index = ids.firstIndex(of: currentId) {
            guard ids.count > 1 else { return false }
            nextId = ids[(index + delta + ids.count) % ids.count]
        } else {
            nextId = delta > 0 ? ids[0] : ids[ids.count - 1]
        }
        appState.selectProjectWindowThread(nextId, in: windowState, on: connection)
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
            case "server", "servers": .server
            case "general": .general
            default: nil
            }
            showSettings(section: section)
        case "chat", "open", "":
            if let deepLink = ConversationDeepLink.parse(from: url) {
                if let conversationId = deepLink.conversationId {
                    if let ref = resolveDeepLinkConversation(id: conversationId, serverId: deepLink.serverId) {
                        openConversationTarget(ref)
                        return
                    }
                    if let projectId = deepLink.projectId,
                       let projectRef = resolveDeepLinkProject(id: projectId, serverId: deepLink.serverId) {
                        // 开放会话未命中时先向服务端拉取一次已关闭会话，仍未命中再回退到项目主页（与 iOS 一致）
                        if let connection = appState.pool.connection(for: projectRef.serverId), connection.isConnected {
                            Task { @MainActor [weak self] in
                                await connection.session.loadClosedThreads(projectId: projectId, reset: true)
                                guard let self else { return }
                                if let ref = self.resolveDeepLinkConversation(id: conversationId, serverId: projectRef.serverId) {
                                    self.openConversationTarget(ref)
                                } else {
                                    self.openProjectTarget(projectRef)
                                }
                            }
                            return
                        }
                        openProjectTarget(projectRef)
                        return
                    }
                } else if let projectId = deepLink.projectId,
                          let projectRef = resolveDeepLinkProject(id: projectId, serverId: deepLink.serverId) {
                    openProjectTarget(projectRef)
                    return
                }
            }
            let sends = query["send"] == "1" || query["send"]?.lowercased() == "true"
            if let botName = query["bot"] {
                let item = appState.sortedConversationItems.first(where: {
                    $0.target.name.localizedCaseInsensitiveCompare(botName) == .orderedSame || $0.target.id == botName
                })
                if let item {
                    if let prompt = query["prompt"], !prompt.isEmpty {
                        // 草稿按会话 id 共享存储，写入目标会话后独立窗口也能读到
                        appState.setDraftPlainText(prompt, for: item.ref)
                    }
                    openConversationTarget(item.ref)
                    if sends {
                        appState.dispatchDraft(for: item.target, connection: item.connection)
                    }
                    return
                }
            }
            if let prompt = query["prompt"], !prompt.isEmpty {
                appState.draftPrompt = prompt
            }
            presentChatPanel(captureContext: false, activateKeyboard: true)
            if sends, let item = appState.selectedConversationItem {
                appState.dispatchDraft(for: item.target, connection: item.connection)
            }
        default:
            presentChatPanel(captureContext: false, activateKeyboard: true)
        }
    }

    /// 跨服务器定位深链会话：指定 serverId 时只查该服务器，否则按连接顺序查找
    private func resolveDeepLinkConversation(id: String, serverId: String?) -> ConversationRef? {
        if let serverId {
            let ref = ConversationRef(serverId: serverId, conversationId: id)
            return appState.target(for: ref) != nil ? ref : nil
        }
        for connection in appState.pool.connections where connection.session.mirror.target(for: id) != nil {
            return ConversationRef(serverId: connection.id, conversationId: id)
        }
        return nil
    }

    /// 跨服务器定位深链项目：指定 serverId 时只查该服务器，否则按连接顺序查找
    private func resolveDeepLinkProject(id: String, serverId: String?) -> ProjectHomeRef? {
        if let serverId {
            guard let connection = appState.pool.connection(for: serverId),
                  connection.session.mirror.project(id: id) != nil else { return nil }
            return ProjectHomeRef(serverId: connection.id, projectId: id)
        }
        for connection in appState.pool.connections where connection.session.mirror.project(id: id) != nil {
            return ProjectHomeRef(serverId: connection.id, projectId: id)
        }
        return nil
    }

    // MARK: - 窗口路由

    /// 打开会话唯一入口：系统通知、菜单栏与深链统一按「默认打开窗口」偏好与对应独立窗口可见态决策
    private func openConversationTarget(_ ref: ConversationRef, fromNotification: Bool = false) {
        let target = appState.target(for: ref)
        if !fromNotification, target == nil { return }
        let route = ConversationStandaloneRoute.resolve(ref: ref, projectId: target?.thread.projectId)
        let isStandaloneVisible: Bool = switch route {
        case .projectWindow(let projectRef, _): projectPanels[projectRef.compositeKey]?.panel.isVisible == true
        case .conversationWindow: botPanels[ref.compositeKey]?.isVisible == true
        }
        let destination: ConversationOpenDestination? = target == nil ? nil : ConversationStandaloneRoute.resolveConversation(
            ref: ref,
            projectId: target?.thread.projectId,
            preference: appState.clientPreferences.notificationOpensIn,
            isStandaloneVisible: isStandaloneVisible
        )
        if fromNotification {
            let effect = reopenCoordinator.handleNotificationClick(
                opensStandaloneWindow: destination?.isStandalone ?? false,
                now: Date()
            )
            if effect.cancelledPendingReopen {
                pendingReopenTask?.cancel()
                pendingReopenTask = nil
            }
            if effect.shouldDismissMainWindow {
                chatWindow?.close()
            }
        }
        switch destination {
        case .standaloneConversation, .standaloneProject:
            openWindow(for: ref)
        case .mainConversation:
            appState.focusConversation(for: ref)
            presentChatPanel(captureContext: false, activateKeyboard: true)
        case .mainProject(let projectRef, let conversationRef):
            focusProjectInMainWindow(projectRef, conversationRef: conversationRef)
        case nil:
            appState.focusConversation(for: ref)
            presentChatPanel(captureContext: false, activateKeyboard: true)
        }
    }

    /// 打开项目唯一入口：菜单栏与深链统一按「默认打开窗口」偏好与项目独立窗口可见态决策
    private func openProjectTarget(_ projectRef: ProjectHomeRef, conversationRef: ConversationRef? = nil) {
        guard let connection = appState.pool.connection(for: projectRef.serverId),
              connection.session.mirror.project(id: projectRef.projectId) != nil else { return }
        let destination = ConversationStandaloneRoute.resolveProject(
            projectRef,
            conversationRef: conversationRef,
            preference: appState.clientPreferences.notificationOpensIn,
            isStandaloneVisible: projectPanels[projectRef.compositeKey]?.panel.isVisible == true
        )
        switch destination {
        case .standaloneProject:
            openProjectWindow(for: projectRef, conversationRef: conversationRef)
        case .mainProject:
            focusProjectInMainWindow(projectRef, conversationRef: conversationRef)
        default:
            break
        }
    }

    /// 主菜单栏可用态：与快捷键共用同一作用域判定，不可用项由 AppKit 原生灰显
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let command = menuItem.representedObject as? AppMenuCommand else { return true }
        return KeyboardShortcutMatcher.allows(command.action, scope: shortcutScope(for: NSApp.keyWindow))
    }

    /// 主菜单栏菜单项：与窗口快捷键共用同一 `performShortcut` 执行入口
    @objc func handleMainMenuShortcut(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? AppMenuCommand else { return }
        let window = NSApp.keyWindow
        let scope = shortcutScope(for: window)
        guard KeyboardShortcutMatcher.allows(command.action, scope: scope) else { return }
        _ = performShortcut(command.action, window: window, scope: scope)
    }

    /// 挂载并随语言设置刷新原生 macOS 主菜单栏
    private func observeMainMenu() {
        withObservationTracking {
            let _ = appState.clientPreferences.language
            AppMainMenu.install(
                commandTarget: self,
                commandAction: #selector(handleMainMenuShortcut(_:))
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeMainMenu() }
        }
    }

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

    private func closeStandalonePanel(for ref: ConversationRef) {
        let key = ref.compositeKey
        appState.setConversationWindowPinned(false, for: ref)
        NSWindow.removeFrame(usingName: Self.standaloneAutosaveName(for: ref))
        if let panel = botPanels.removeValue(forKey: key) {
            panel.orderOut(nil)
        }
    }

    private func toggleStandalonePin(for ref: ConversationRef) {
        let key = ref.compositeKey
        let shouldPin = !appState.pinnedConversationKeys.contains(key)
        appState.setConversationWindowPinned(shouldPin, for: ref)
        botPanels[key]?.isPinned = shouldPin
    }

    /// 项目独立窗口关闭清理：丢弃未发送草稿并刷新前台焦点（窗口面板保留以便再次打开）
    private func cleanupProjectWindow(key: String) {
        guard let entry = projectPanels[key] else { return }
        appState.closeProjectWindow(entry.state)
        syncFocusedConversation()
    }

    /// 关闭项目独立窗口（⌘W / Esc / 关闭按钮共用）
    private func closeProjectPanel(for key: String) {
        guard let entry = projectPanels[key] else { return }
        cleanupProjectWindow(key: key)
        entry.panel.orderOut(nil)
    }

    /// 项目独立窗口置顶开关（按项目窗口键跨重启持久化）
    private func toggleProjectWindowPin(for key: String) {
        guard let entry = projectPanels[key] else { return }
        let windowKey = entry.state.windowKey
        let shouldPin = !appState.pinnedConversationKeys.contains(windowKey)
        appState.setWindowPinned(shouldPin, forWindowKey: windowKey)
        entry.panel.isPinned = shouldPin
    }

    /// 从项目独立窗口回到主窗口：展开该项目并聚焦当前选中会话；无指定会话时选中首条开放会话，无会话则显示项目空态
    private func focusProjectInMainWindow(_ projectRef: ProjectHomeRef, conversationRef: ConversationRef?) {
        if let conversationRef,
           let target = appState.target(for: conversationRef),
           target.thread.projectId == projectRef.projectId {
            appState.focusConversation(for: conversationRef)
        } else {
            appState.openProjectInMain(projectRef)
        }
        presentChatPanel(captureContext: false, activateKeyboard: true)
    }

    /// 打开或聚焦项目独立两栏窗口；同一项目重复打开聚焦已有窗口，并可按传入会话切换选中
    func openProjectWindow(for projectRef: ProjectHomeRef, conversationRef: ConversationRef? = nil) {
        guard let connection = appState.pool.connection(for: projectRef.serverId),
              connection.session.mirror.project(id: projectRef.projectId) != nil else { return }
        let key = projectRef.compositeKey
        let panel: FloatingPanel
        let windowState: ProjectWindowState
        if let existing = projectPanels[key] {
            panel = existing.panel
            windowState = existing.state
            appState.registerProjectWindow(windowState)
            if let conversationRef,
               conversationRef.serverId == projectRef.serverId,
               let thread = connection.session.mirror.thread(id: conversationRef.conversationId),
               thread.projectId == projectRef.projectId {
                appState.selectProjectWindowThread(thread.id, in: windowState, on: connection)
            }
        } else {
            let createdState = ProjectWindowState(
                projectRef: projectRef,
                initialThreadId: conversationRef?.serverId == projectRef.serverId ? conversationRef?.conversationId : nil
            )
            let createdPanel = makeProjectPanel(for: projectRef, windowState: createdState, key: key)
            projectPanels[key] = (createdPanel, createdState)
            appState.registerProjectWindow(createdState)
            panel = createdPanel
            windowState = createdState
        }

        let visibleStandaloneCount = botPanels.values.filter(\.isVisible).count
            + projectPanels.values.filter { $0.panel.isVisible }.count
        if !panel.isVisible {
            panel.orderFrontCentered(cascadeIndex: visibleStandaloneCount + 1)
        } else {
            panel.orderFrontRegardless()
        }
        if let ref = windowState.selectedConversationRef {
            appState.notifications.clearNotifications(for: ref)
        }
        appState.bumpFocus(forWindowKey: windowState.windowKey)
        NSApp.activate()
        panel.makeKey()
    }

    private func makeProjectPanel(for projectRef: ProjectHomeRef, windowState: ProjectWindowState, key: String) -> FloatingPanel {
        let actions = ChatWindowActions(
            onDismiss: { [weak self] in self?.closeProjectPanel(for: key) },
            onFocusProjectInMainWindow: { [weak self] project, conversation in
                self?.focusProjectInMainWindow(project, conversationRef: conversation)
            },
            onBotDeleted: { [weak self] deleted in self?.closeStandalonePanel(for: deleted) },
            onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
            onTogglePin: { [weak self] in self?.toggleProjectWindowPin(for: key) }
        )
        let panel = FloatingPanel(
            contentViewController: ChatShell.standaloneProjectController(
                state: appState,
                projectWindowState: windowState,
                actions: actions
            ),
            toolbarIdentifier: "LuluBotProjectWindow-\(key)",
            frameAutosaveName: Self.projectWindowAutosaveName(for: projectRef),
            initialSize: WindowLayout.mainDefaultSize,
            minSize: WindowLayout.mainMinSize
        )
        panel.isPinned = appState.pinnedConversationKeys.contains(windowState.windowKey)
        panel.onEscape = { [weak self] in self?.closeProjectPanel(for: key) }
        panel.onClose = { [weak self] in self?.cleanupProjectWindow(key: key) }
        return panel
    }

    /// 调试路由：在正在查看的项目独立窗口内开启草稿会话（用于沙箱截图验收）
    private func startProjectDraftInFrontProjectWindow() {
        let entry: (key: String, panel: FloatingPanel, state: ProjectWindowState)?
        if let keyWindow = NSApp.keyWindow, let match = projectPanels.first(where: { $0.value.panel === keyWindow }) {
            entry = (match.key, match.value.panel, match.value.state)
        } else if let visible = projectPanels.first(where: { $0.value.panel.isVisible }) {
            entry = (visible.key, visible.value.panel, visible.value.state)
        } else if let first = projectPanels.first {
            entry = (first.key, first.value.panel, first.value.state)
        } else {
            entry = nil
        }
        guard let entry,
              let connection = appState.pool.connection(for: entry.state.projectRef.serverId),
              let project = connection.session.mirror.project(id: entry.state.projectRef.projectId) else { return }
        appState.startProjectDraft(
            projectId: project.id,
            botId: project.leadBotId,
            on: connection,
            in: entry.state
        )
        entry.panel.makeKey()
    }

    func toggleQuickEntry(forceShow: Bool) {
        if let window = chatWindow, window.isVisible, !forceShow, window.isKeyWindow {
            window.close()
            return
        }
        appState.beginQuickEntry()
        presentChatPanel(captureContext: true, activateKeyboard: true)
    }

    // MARK: - 全局快捷键

    private struct RegisteredHotKeyEntry: Equatable {
        /// nil 表示主窗口唤起快捷键，否则为 `ConversationRef.compositeKey`
        let targetKey: String?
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
            onSelectTarget: { [weak self] envelope, ref in
                guard let self else { return }
                self.appState.prepareSelectionForCompose(envelope, ref: ref)
                self.openWindow(for: ref)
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
                entries.append(RegisteredHotKeyEntry(targetKey: nil, combo: mainCombo))
            }
            for item in appState.sortedConversationItems {
                let bot = item.target.bot
                if let combo = bot.hotKey {
                    entries.append(RegisteredHotKeyEntry(targetKey: item.ref.compositeKey, combo: combo))
                }
            }
            wanted = entries
        }

        guard wanted != registeredHotKeys else { return }
        registeredHotKeys = wanted

        let bindings: [(combo: HotKeyCombo, action: @MainActor () -> Void)] = wanted.map { entry in
            guard let key = entry.targetKey, let ref = ConversationRef(rawValue: key) else {
                return (entry.combo, { [weak self] in self?.toggleQuickEntry(forceShow: false) })
            }
            return (entry.combo, { [weak self] in self?.toggleStandaloneBotWindow(for: ref) })
        }

        let failed = hotKeyManager.replaceAll(bindings)
        if !appState.isRecordingHotKey {
            appState.unavailableHotKeys = Set(failed)
        }
    }

    /// 按下单个 Bot 专属全局快捷键时：已聚焦则隐藏，否则打开/前置该 Bot 独立窗口
    func toggleStandaloneBotWindow(for ref: ConversationRef) {
        let key = ref.compositeKey
        if let panel = botPanels[key], panel.isVisible, panel.isKeyWindow {
            panel.orderOut(nil)
            return
        }
        guard appState.bot(for: ref) != nil else { return }
        openWindow(for: ref)
    }

    /// 菜单栏点击某个 Bot 时直接打开其独立窗口
    func openBotConversation(_ bot: Bot, serverId: String = ServerIdentifier.local) {
        openWindow(for: ConversationRef(serverId: serverId, conversationId: bot.id))
    }

    /// 打开或聚焦指定会话的独立窗口：项目会话一律转调项目独立两栏窗口并选中该会话，私聊会话打开 Bot 独立聊天窗口
    func openWindow(for ref: ConversationRef) {
        // 统一源头收口：通知、顶栏「在新窗口中打开」、快捷键等任何入口都不会把项目会话错开成无侧栏聊天独立窗
        if case .projectWindow(let projectRef, let conversationRef) = ConversationStandaloneRoute.resolve(
            ref: ref,
            projectId: appState.target(for: ref)?.thread.projectId
        ) {
            openProjectWindow(for: projectRef, conversationRef: conversationRef)
            return
        }
        let key = ref.compositeKey
        let panel: FloatingPanel
        if let existing = botPanels[key] {
            panel = existing
        } else {
            let created = makeStandaloneBotPanel(for: ref)
            botPanels[key] = created
            panel = created
        }

        let visibleStandaloneCount = botPanels.values.filter(\.isVisible).count
        if !panel.isVisible {
            panel.orderFrontCentered(cascadeIndex: visibleStandaloneCount + 1)
        } else {
            panel.orderFrontRegardless()
        }
        appState.notifications.clearNotifications(for: ref)
        appState.bumpFocus(for: ref)
        NSApp.activate()
        panel.makeKey()
    }

    private func makeStandaloneBotPanel(for ref: ConversationRef) -> FloatingPanel {
        let key = ref.compositeKey
        let actions = ChatWindowActions(
            onDismiss: { [weak self] in self?.botPanels[key]?.orderOut(nil) },
            onFocusInMainWindow: { [weak self] target in
                self?.appState.focusConversation(for: target)
                self?.presentChatPanel(captureContext: false, activateKeyboard: true)
            },
            onBotDeleted: { [weak self] deleted in self?.closeStandalonePanel(for: deleted) },
            onShowPermissions: { [weak self] in self?.showSettings(section: .general) },
            onTogglePin: { [weak self] in self?.toggleStandalonePin(for: ref) }
        )
        let panel = FloatingPanel(
            contentViewController: ChatShell.standaloneController(state: appState, conversationRef: ref, actions: actions),
            toolbarIdentifier: "LuluBotStandalone-\(key)",
            frameAutosaveName: Self.standaloneAutosaveName(for: ref),
            initialSize: FloatingPanel.standaloneDefaultSize,
            minSize: FloatingPanel.standaloneMinSize
        )
        panel.isPinned = appState.pinnedConversationKeys.contains(key)
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    private func presentChatPanel(captureContext: Bool, activateKeyboard: Bool) {
        cancelPendingReopen()
        enterDock()
        let window = chatWindow ?? makeChatWindow()
        chatWindow = window

        // 先让窗口进入可见状态，再激活主应用（配合 Helper 的 yieldActivation），使系统从全屏 Space 切回主窗口所在桌面 Space
        if !window.isVisible {
            window.orderFrontCentered()
        } else {
            window.makeKeyAndOrderFront(nil)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        if let activeRef = appState.selectedConversationRef {
            appState.notifications.clearNotifications(for: activeRef)
        }

        if captureContext {
            Task { @MainActor [weak self, weak window] in
                try? await Task.sleep(for: .milliseconds(16))
                await self?.appState.prepareQuickEntryContextAsync()
                if activateKeyboard {
                    self?.appState.panelFocusRevision += 1
                    // 选中内容已采集完，激活窗口（工具栏、红绿灯呈激活态）
                    NSApp.activate()
                    window?.makeKey()
                }
            }
        } else if activateKeyboard {
            appState.panelFocusRevision += 1
            NSApp.activate()
            window.makeKey()
        }
    }

    private func makeChatWindow() -> MainChatWindow {
        let actions = ChatWindowActions(
            onDismiss: { [weak self] in self?.chatWindow?.close() },
            onOpenWindow: { [weak self] ref in self?.openWindow(for: ref) },
            onOpenProjectWindow: { [weak self] projectRef, conversationRef in
                self?.openProjectWindow(for: projectRef, conversationRef: conversationRef)
            },
            onBotDeleted: { [weak self] deleted in self?.closeStandalonePanel(for: deleted) },
            onOpenSettings: { [weak self] in self?.showSettings() },
            onOpenServerSettings: { [weak self] in self?.showSettings(section: .server) },
            onShowPermissions: { [weak self] in self?.showSettings(section: .general) }
        )
        return MainChatWindow(
            contentViewController: ChatShell.mainController(state: appState, actions: actions),
            frameAutosaveName: Self.mainPanelAutosaveName
        )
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
