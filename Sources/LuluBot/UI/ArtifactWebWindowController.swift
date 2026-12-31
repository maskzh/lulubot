import AppKit
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// macOS 纯透明无标题栏网页制品预览窗（仅承接 web 制品的独立预览窗）：
/// - 启用 `.fullSizeContentView`、`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`、`titlebarSeparatorStyle = .none`，网页直接铺满窗口顶端，不加任何毛玻璃或渐隐遮罩；
/// - 右侧工具栏仅保留刷新按钮，同时默默同步 `window.title`（供窗口菜单与 Mission Control 识别）以及明暗外观。
@MainActor
final class ArtifactWebWindowController: NSObject, NSToolbarDelegate {
    static let shared = ArtifactWebWindowController()

    /// 预览窗口默认尺寸
    private static let defaultSize = NSSize(width: 960, height: 700)
    /// 预览窗口最小尺寸
    private static let minSize = NSSize(width: 520, height: 420)
    /// 窗口位置与尺寸持久化键名
    private static let frameAutosaveName = "LuluBotArtifactWebWindowFrame"

    @Observable
    fileprivate final class ViewerState {
        var serverId: String?
        var reference: ArtifactReference?
        var url: URL?
        var reloadToken = 0
    }

    private let viewerState = ViewerState()
    private var window: NSWindow?
    private var currentPageTheme: ArtifactPageTheme?
    private var appAppearanceObservation: NSKeyValueObservation?

    private override init() {
        super.init()
    }

    /// 当前网页预览窗口（未打开过时为 nil，供快捷键作用域识别）
    var activeWindow: NSWindow? { window }

    /// 刷新当前网页制品（⌘R 与工具栏刷新按钮共用）
    func reload() {
        viewerState.reloadToken += 1
    }

    func open(reference: ArtifactReference, url: URL, serverId: String) {
        viewerState.serverId = serverId
        viewerState.reference = reference
        viewerState.url = url
        viewerState.reloadToken += 1
        currentPageTheme = nil

        let targetWindow = ensureWindow()
        targetWindow.title = reference.id
        applyCurrentAppearance(to: targetWindow)
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// 移出远程服务器时关闭该服对应的已打开网页预览窗，避免残留失效连接
    func closeIfServerRemoved(_ serverId: String) {
        guard viewerState.serverId == serverId else { return }
        viewerState.serverId = nil
        viewerState.reference = nil
        viewerState.url = nil
        window?.close()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window { return existing }

        let rootView = ArtifactWebWindowHostView(
            viewerState: viewerState,
            onTitleChange: { [weak self] title in
                guard let self, let window = self.window else { return }
                let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                window.title = trimmed.isEmpty ? (self.viewerState.reference?.id ?? L("网页", "Web Page")) : trimmed
            },
            onThemeChange: { [weak self] theme in
                self?.applyPageTheme(theme)
            }
        )
        let hosting = NSHostingView(rootView: rootView)

        let created = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: ArtifactWindowChrome.styleMask,
            backing: .buffered,
            defer: false
        )
        created.minSize = Self.minSize
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.moveToActiveSpace, .managed, .fullScreenAuxiliary]
        ArtifactWindowChrome.configure(window: created, toolbarDelegate: self)

        created.center()
        created.setFrameAutosaveName(Self.frameAutosaveName)
        created.contentView = hosting
        window = created
        observeAppAppearanceIfNeeded()
        applyCurrentAppearance(to: created)
        return created
    }

    /// 监听系统与 `NSApp.appearance` 的明暗切换，实时同步窗口与内容区外观
    private func observeAppAppearanceIfNeeded() {
        guard appAppearanceObservation == nil else { return }
        appAppearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            if Foundation.Thread.isMainThread {
                MainActor.assumeIsolated { self?.handleAppAppearanceChange() }
            } else {
                Task { @MainActor [weak self] in self?.handleAppAppearanceChange() }
            }
        }
    }

    private func handleAppAppearanceChange() {
        guard let window else { return }
        applyCurrentAppearance(to: window)
    }

    /// 同步透明标题栏底色与明暗前景，同时保持内容区与 `WKWebView` 跟随系统/App 外观
    private func applyPageTheme(_ theme: ArtifactPageTheme?) {
        currentPageTheme = theme
        guard let window else { return }
        applyCurrentAppearance(to: window)
    }

    private func applyCurrentAppearance(to window: NSWindow) {
        _ = ArtifactWindowAppearancePlan.apply(
            to: window,
            appAppearance: NSApp.effectiveAppearance,
            pageTheme: currentPageTheme
        )
    }

    @objc private func handleReload() {
        reload()
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ArtifactWindowChrome.toolbarItemIdentifiers
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ArtifactWindowChrome.toolbarItemIdentifiers
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        ArtifactWindowChrome.makeToolbarItem(
            identifier: itemIdentifier,
            target: self,
            reloadAction: #selector(handleReload)
        )
    }
}

private struct ArtifactWebWindowHostView: View {
    let viewerState: ArtifactWebWindowController.ViewerState
    let onTitleChange: (String?) -> Void
    let onThemeChange: (ArtifactPageTheme?) -> Void

    var body: some View {
        if let reference = viewerState.reference, let url = viewerState.url {
            ArtifactViewerContent(
                reference: reference,
                url: url,
                externalReloadToken: viewerState.reloadToken,
                onTitleChange: onTitleChange,
                onThemeChange: onThemeChange
            )
        }
    }
}
