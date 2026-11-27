import AppKit
import BotDockCore
import SwiftUI

/// BotDock 原生 macOS 应用入口（Menu Bar + 全局快捷键浮窗 + 轻量结果弹窗）
@main
struct BotDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                state: delegate.appState,
                onOpenQuickEntry: { delegate.toggleQuickEntry(forceShow: true) },
                onOpenNewBot: { delegate.showNewBotWindow() },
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

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 作为常驻菜单栏工具运行，不在 Dock 占位
        NSApp.setActivationPolicy(.accessory)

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

    func toggleQuickEntry(forceShow: Bool) {
        if let panel = quickEntryPanel, panel.isVisible, !forceShow {
            panel.orderOut(nil)
            return
        }

        appState.prepareQuickEntryContext()
        if quickEntryPanel == nil {
            let panel = QuickEntryPanel(
                contentView: QuickEntryView(state: appState) { [weak self] in
                    self?.quickEntryPanel?.orderOut(nil)
                }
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
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "BotDock 结果 · \(task.botName)"
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.center()
        window.contentView = NSHostingView(
            rootView: ResultPanelView(task: task, state: appState) { [weak window] in
                window?.close()
            }
        )
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        resultWindow = window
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
}
