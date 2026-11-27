import AppKit
import BotDockCore
import SwiftUI

/// BotDock 原生 macOS 应用入口（菜单栏 + 统一聊天与快速输入浮层 + 独立 Bot 设置面板 + 应用设置）
@main
struct BotDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                state: delegate.appState,
                onOpenQuickEntry: { delegate.toggleQuickEntry(forceShow: true) },
                onOpenBotChat: { delegate.openBotConversation($0) },
                onOpenBotSettings: { delegate.showBotSettings(for: $0) },
                onOpenResult: { delegate.presentTaskInChatPanel($0, activateKeyboard: true) },
                onShowPermissions: { delegate.showPermissionGuide() },
                onOpenSettings: { delegate.showSettings() }
            )
        } label: {
            Image(systemName: delegate.appState.activeTaskCount > 0 ? "paperplane.fill" : "paperplane")
        }
        .menuBarExtraStyle(.menu)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// 浮层上屏后等待一帧再采集上下文，保证首帧先渲染出来
    private static let captureDelayAfterShow: TimeInterval = 0.016

    let appState = AppState()
    private let hotKeyManager = HotKeyManager()
    /// 聊天与追问合一的唯一浮动面板
    private var chatPanel: FloatingPanel?
    private var permissionWindow: NSWindow?
    private let settingsWindow = SettingsWindowController()
    private let botSettingsWindow = BotSettingsWindowController()
    /// 是否已展示过首次启动权限引导
    private static let didShowPermissionGuideKey = "didShowPermissionGuide"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 作为常驻菜单栏工具运行，不在 Dock 占位
        NSApp.setActivationPolicy(.accessory)
        // 注册 macOS 右键 Services 提供者
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        appState.onPresentResult = { [weak self] task in
            self?.presentTaskInChatPanel(task, activateKeyboard: false)
        }

        hotKeyManager.registerDefaultHotKey { [weak self] in
            self?.toggleQuickEntry(forceShow: false)
        }

        installDebugSnapshotIfNeeded()

        // 用户在系统设置中打开开关后，把引导窗口带回前台
        appState.permissions.onGranted = { [weak self] _ in
            guard let window = self?.permissionWindow, window.isVisible else { return }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: Self.didShowPermissionGuideKey) || !appState.permissions.isGranted(.accessibility) {
            defaults.set(true, forKey: Self.didShowPermissionGuideKey)
            showPermissionGuide()
        }
    }

    func showSettings() {
        settingsWindow.show(state: appState)
    }

    func showBotSettings(for bot: Bot) {
        botSettingsWindow.show(botId: bot.id, state: appState) { [weak self] selected in
            self?.openBotConversation(selected)
        }
    }

    // MARK: - 调试截图（仅设置 BOTDOCK_SNAPSHOT_DIR 时启用，用于开发验收界面）

    /// 触发调试截图的分布式通知名
    private static let debugSnapshotNotification = Notification.Name("com.maskzh.BotDock.debugSnapshot")

    private func installDebugSnapshotIfNeeded() {
        guard let dir = ProcessInfo.processInfo.environment["BOTDOCK_SNAPSHOT_DIR"] else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: Self.debugSnapshotNotification,
            object: nil,
            queue: .main
        ) { note in
            let tag = note.object as? String ?? "snap"
            Task { @MainActor in
                if tag.hasPrefix("settings-"), let index = Int(tag.dropFirst("settings-".count)) {
                    self.showSettings()
                    self.settingsWindow.selectTab(index)
                    try? await Task.sleep(for: .milliseconds(500))
                } else if tag == "bot", let first = self.appState.selectedBot {
                    self.showBotSettings(for: first)
                    try? await Task.sleep(for: .milliseconds(500))
                } else if tag == "quick" {
                    self.toggleQuickEntry(forceShow: true)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                    guard let view = window.contentView?.superview ?? window.contentView,
                          let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    let url = URL(fileURLWithPath: dir).appendingPathComponent("\(tag)-\(index).png")
                    try? rep.representation(using: .png, properties: [:])?.write(to: url)
                }
            }
        }
    }

    // MARK: - 权限引导

    func showPermissionGuide() {
        appState.refreshPermissions()
        if permissionWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: PermissionGuideView(
                permissions: appState.permissions,
                onDone: { [weak self] in self?.permissionWindow?.close() }
            )))
            window.title = "BotDock 权限"
            window.level = .floating
            window.styleMask = [.titled, .closable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.center()
            permissionWindow = window
        }
        NSApp.activate()
        permissionWindow?.makeKeyAndOrderFront(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager.unregister()
    }

    // MARK: - macOS 右键 Services 入口（由 Info.plist NSServices 路由至此）

    @objc func sendTextToBotDock(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let text = pboard.string(forType: .string)
        appState.prepareContextFromService(selectedText: text, filePaths: [])
        presentChatPanel(captureContext: false, dismissOnBlur: true, activateKeyboard: true)
    }

    @objc func sendFilesToBotDock(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentChatPanel(captureContext: false, dismissOnBlur: true, activateKeyboard: true)
    }

    // MARK: - 统一聊天与快速输入浮层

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

    /// 在同一个统一聊天浮层中展示任务结果或创建引导（固定在同一位置，不再跳到角落，底部输入框直接继续对话）
    func presentTaskInChatPanel(_ task: DispatchTask, activateKeyboard: Bool) {
        appState.focusConversation(for: task.botId, task: task)
        presentChatPanel(
            captureContext: false,
            dismissOnBlur: false,
            activateKeyboard: activateKeyboard
        )
    }

    private func presentChatPanel(
        captureContext: Bool,
        dismissOnBlur: Bool,
        activateKeyboard: Bool
    ) {
        let panel = chatPanel ?? makeChatPanel()
        chatPanel = panel
        // 仅当焦点切到外部应用时自动收起；切到 Bot 设置 / 应用设置等 BotDock 自身窗口时保留聊天浮层
        panel.onResignKey = dismissOnBlur ? { [weak panel] in
            DispatchQueue.main.async {
                guard let panel, panel.isVisible else { return }
                let focusedOwnWindow = NSApp.isActive && NSApp.keyWindow != nil && NSApp.keyWindow !== panel
                if !focusedOwnWindow {
                    panel.orderOut(nil)
                }
            }
        } : nil

        if !panel.isVisible {
            panel.orderFrontCentered()
        } else {
            panel.orderFrontRegardless()
        }

        if captureContext {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureDelayAfterShow) { [weak self, weak panel] in
                self?.appState.prepareQuickEntryContext()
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
            onShowPermissions: { [weak self] in self?.showPermissionGuide() },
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
}
