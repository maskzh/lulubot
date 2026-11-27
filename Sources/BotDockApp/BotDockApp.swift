import AppKit
import BotDockCore
import SwiftUI

/// BotDock 原生 macOS 应用入口（Menu Bar + 全局快捷键浮窗 + 右键 Services + 轻量结果弹窗）
@main
struct BotDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                state: delegate.appState,
                onOpenQuickEntry: { delegate.toggleQuickEntry(forceShow: true) },
                onOpenNewBot: { delegate.showNewBotWindow() },
                onOpenSettings: { delegate.showSettingsWindow() },
                onOpenResult: { delegate.showResultWindow(for: $0) }
            )
        } label: {
            Label {
                Text(delegate.appState.activeTaskCount > 0 ? "\(delegate.appState.activeTaskCount)" : "BotDock")
            } icon: {
                Image(systemName: delegate.appState.activeTaskCount > 0 ? "paperplane.fill" : "paperplane")
            }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let appState = AppState()
    private let hotKeyManager = HotKeyManager()
    private var quickEntryPanel: QuickEntryPanel?
    private var resultWindow: NSWindow?
    private var newBotWindow: NSWindow?
    private var settingsWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 作为常驻菜单栏工具运行，不在 Dock 占位
        NSApp.setActivationPolicy(.accessory)
        // 注册 macOS 右键 Services 提供者
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        appState.onPresentResult = { [weak self] task in
            self?.showResultWindow(for: task)
        }

        hotKeyManager.registerDefaultHotKey { [weak self] in
            self?.toggleQuickEntry(forceShow: false)
        }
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
        presentQuickEntryPanel()
    }

    @objc func sendFilesToBotDock(
        _ pboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        appState.prepareContextFromService(selectedText: nil, filePaths: urls.map(\.path))
        presentQuickEntryPanel()
    }

    // MARK: - 窗口调度

    func toggleQuickEntry(forceShow: Bool) {
        if let panel = quickEntryPanel, panel.isVisible, !forceShow {
            panel.orderOut(nil)
            return
        }
        appState.prepareQuickEntryContext()
        presentQuickEntryPanel()
    }

    private func presentQuickEntryPanel() {
        if quickEntryPanel == nil {
            let panel = QuickEntryPanel(
                contentView: QuickEntryView(
                    state: appState,
                    onDismiss: { [weak self] in
                        self?.quickEntryPanel?.orderOut(nil)
                    },
                    onRegionScreenshot: { [weak self] in
                        self?.appState.captureRegionScreenshot(
                            hidePanel: { [weak self] in self?.quickEntryPanel?.orderOut(nil) },
                            showPanel: { [weak self] in self?.quickEntryPanel?.showCenteredOnActiveScreen() }
                        )
                    },
                    onOpenSettings: { [weak self] in
                        self?.quickEntryPanel?.orderOut(nil)
                        self?.showSettingsWindow()
                    }
                )
            )
            panel.onEscape = { [weak panel] in
                panel?.orderOut(nil)
            }
            quickEntryPanel = panel
        }
        quickEntryPanel?.showCenteredOnActiveScreen()
    }

    func showResultWindow(for task: DispatchTask) {
        resultWindow?.close()
        // 不激活 BotDock、不抢当前输入焦点；用户点击面板（如追问输入框）时才成为 key window
        let window = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 360),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        window.title = "BotDock 结果 · \(task.botName)"
        window.level = .floating
        window.isFloatingPanel = true
        window.becomesKeyOnlyIfNeeded = true
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(
            rootView: ResultPanelView(task: task, state: appState) { [weak window] in
                window?.close()
            }
        )
        positionAtTopRight(window)
        window.orderFrontRegardless()
        resultWindow = window
    }

    /// 结果面板贴靠鼠标所在屏幕的右上角（类似系统通知位置）
    private func positionAtTopRight(_ window: NSWindow) {
        /// 结果面板距屏幕可见区域边缘的间距
        let margin: CGFloat = 16
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLoc, $0.frame, false) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else {
            window.center()
            return
        }
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(x: visible.maxX - size.width - margin, y: visible.maxY - size.height - margin))
    }

    func showNewBotWindow() {
        newBotWindow?.close()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "新建 Bot"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(
            rootView: NewBotSheet(state: appState) { [weak window] in
                window?.close()
            }
        )
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        newBotWindow = window
    }

    func showSettingsWindow() {
        settingsWindow?.close()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 640),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BotDock 功能开关与设置"
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(
            rootView: SettingsView(state: appState) { [weak window] in
                window?.close()
            }
        )
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow = window
    }
}
