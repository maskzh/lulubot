import AppKit
import BotDockCore
import SwiftUI

/// BotDock 原生 macOS 应用入口（菜单栏 + 全局快捷键浮层 + 右键 Services + 结果浮层）
@main
struct BotDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                state: delegate.appState,
                onOpenQuickEntry: { delegate.toggleQuickEntry(forceShow: true) },
                onOpenResult: { delegate.showResultPanel(for: $0) },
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
    private var quickEntryPanel: FloatingPanel?
    private var resultPanel: FloatingPanel?
    private var permissionWindow: NSWindow?
    private let settingsWindow = SettingsWindowController()
    /// 是否已展示过首次启动权限引导
    private static let didShowPermissionGuideKey = "didShowPermissionGuide"

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 作为常驻菜单栏工具运行，不在 Dock 占位
        NSApp.setActivationPolicy(.accessory)
        // 注册 macOS 右键 Services 提供者
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        appState.onPresentResult = { [weak self] task in
            self?.showResultPanel(for: task)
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
        quickEntryPanel?.orderOut(nil)
        settingsWindow.show(state: appState)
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
                // tag 形如 settings-<页签序号> 时先打开设置并切换页签，quick 时先打开快速输入
                if tag.hasPrefix("settings-"), let index = Int(tag.dropFirst("settings-".count)) {
                    self.showSettings()
                    self.settingsWindow.selectTab(index)
                    try? await Task.sleep(for: .milliseconds(500))
                } else if tag == "quick" {
                    self.toggleQuickEntry(forceShow: true)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                for (index, window) in NSApp.windows.enumerated() where window.isVisible {
                    // 渲染包含标题栏/工具栏的整个窗口视图层级（自身窗口无需屏幕录制权限）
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
        quickEntryPanel?.orderOut(nil)
        if permissionWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: PermissionGuideView(
                permissions: appState.permissions,
                onDone: { [weak self] in self?.permissionWindow?.close() }
            )))
            window.title = "BotDock 权限"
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
        presentQuickEntry(captureContext: false)
    }

    @objc func sendFilesToBotDock(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentQuickEntry(captureContext: false)
    }

    // MARK: - 快速输入浮层

    func toggleQuickEntry(forceShow: Bool) {
        if let panel = quickEntryPanel, panel.isVisible, !forceShow {
            panel.orderOut(nil)
            return
        }
        appState.beginQuickEntry()
        presentQuickEntry(captureContext: true)
    }

    /// 先上屏（不取 key，目标 App 保持键盘焦点），下一帧采集上下文（含 ⌘C 回退），最后再取得 key
    private func presentQuickEntry(captureContext: Bool) {
        let panel = quickEntryPanel ?? makeQuickEntryPanel()
        quickEntryPanel = panel
        panel.orderFrontCentered()
        guard captureContext else {
            panel.makeKey()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.captureDelayAfterShow) { [weak self, weak panel] in
            self?.appState.prepareQuickEntryContext()
            panel?.makeKey()
        }
    }

    private func makeQuickEntryPanel() -> FloatingPanel {
        let panel = FloatingPanel(rootView: QuickEntryView(
            state: appState,
            onDismiss: { [weak self] in self?.quickEntryPanel?.orderOut(nil) },
            onShowPermissions: { [weak self] in self?.showPermissionGuide() },
            onOpenSettings: { [weak self] in self?.showSettings() },
            onRegionScreenshot: { [weak self] in
                guard let self else { return }
                self.appState.captureRegionScreenshot(
                    hidePanel: { [weak self] in self?.quickEntryPanel?.orderOut(nil) },
                    showPanel: { [weak self] in
                        self?.quickEntryPanel?.orderFrontCentered()
                        self?.quickEntryPanel?.makeKey()
                    }
                )
            }
        ))
        panel.onEscape = { [weak panel] in panel?.orderOut(nil) }
        // 点击浮层外部即收起（框选截图期间浮层已隐藏，不受影响）
        panel.onResignKey = { [weak panel] in panel?.orderOut(nil) }
        return panel
    }

    // MARK: - 结果浮层

    func showResultPanel(for task: DispatchTask) {
        resultPanel?.close()
        let panel = FloatingPanel(rootView: ResultPanelView(task: task, state: appState) { [weak self] in
            self?.resultPanel?.close()
        })
        panel.onEscape = { [weak panel] in panel?.close() }
        panel.orderFrontTopRight()
        resultPanel = panel
    }
}
