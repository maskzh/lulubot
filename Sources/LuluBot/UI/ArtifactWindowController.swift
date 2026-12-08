import AppKit
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// macOS 原生单行沉浸式 Artifact 预览窗：
/// - 使用系统 `NSToolbar`（`.unifiedCompact` + `titlebarAppearsTransparent = true`）将标题、刷新与外部打开按钮收纳进与红绿灯同行的单行玻璃工具栏；
/// - 页面加载完成后自动同步 `window.title`、`window.backgroundColor` 与明暗外观，消除暗色网页顶部白条。
@MainActor
final class ArtifactWindowController: NSObject, NSToolbarDelegate {
    static let shared = ArtifactWindowController()

    /// 预览窗口默认尺寸
    private static let defaultSize = NSSize(width: 960, height: 700)
    /// 预览窗口最小尺寸
    private static let minSize = NSSize(width: 520, height: 420)
    /// 窗口位置与尺寸持久化键名
    private static let frameAutosaveName = "LuluBotArtifactWindowFrame"
    /// 原生工具栏标识
    private static let toolbarIdentifier = NSToolbar.Identifier("LuluBotArtifactToolbar")
    /// 刷新按钮工具栏项标识
    private static let reloadItemId = NSToolbarItem.Identifier("artifact.reload")
    /// 在浏览器中打开工具栏项标识
    private static let browserItemId = NSToolbarItem.Identifier("artifact.openInBrowser")

    @Observable
    fileprivate final class ViewerState {
        var reference: ArtifactReference?
        var url: URL?
        var externalURL: URL?
        var reloadToken = 0
    }

    private let viewerState = ViewerState()
    private var window: NSWindow?
    private var currentPageTheme: ArtifactPageTheme?
    private var appAppearanceObservation: NSKeyValueObservation?

    private override init() {
        super.init()
    }

    func open(reference: ArtifactReference, url: URL, externalURL: URL?) {
        viewerState.reference = reference
        viewerState.url = url
        viewerState.externalURL = externalURL
        viewerState.reloadToken += 1
        currentPageTheme = nil

        let targetWindow = ensureWindow()
        targetWindow.title = reference.id
        targetWindow.subtitle = reference.version.map { "v\($0)" } ?? ""
        applyCurrentAppearance(to: targetWindow)
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window { return existing }

        let rootView = ArtifactWindowHostView(
            viewerState: viewerState,
            onTitleChange: { [weak self] title in
                guard let self, let window = self.window else { return }
                let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                window.title = trimmed.isEmpty ? (self.viewerState.reference?.id ?? "Artifact") : trimmed
            },
            onThemeChange: { [weak self] theme in
                self?.applyPageTheme(theme)
            }
        )
        let hosting = NSHostingView(rootView: rootView)

        let created = NSWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        created.minSize = Self.minSize
        created.titleVisibility = .visible
        created.titlebarAppearsTransparent = true
        created.toolbarStyle = .unifiedCompact
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.moveToActiveSpace, .managed, .fullScreenAuxiliary]

        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        created.toolbar = toolbar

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
            if Thread.isMainThread {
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
        viewerState.reloadToken += 1
    }

    @objc private func handleOpenInBrowser() {
        guard let url = viewerState.externalURL ?? viewerState.url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reloadItemId, Self.browserItemId]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.reloadItemId, Self.browserItemId]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case Self.reloadItemId:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = L("刷新", "Reload")
            item.toolTip = L("刷新页面", "Reload")
            item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(handleReload)
            return item
        case Self.browserItemId:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = L("在浏览器中打开", "Open in Browser")
            item.toolTip = L("在默认浏览器中打开", "Open in Default Browser")
            item.image = NSImage(systemSymbolName: "safari", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(handleOpenInBrowser)
            return item
        default:
            return nil
        }
    }
}

private struct ArtifactWindowHostView: View {
    let viewerState: ArtifactWindowController.ViewerState
    let onTitleChange: (String?) -> Void
    let onThemeChange: (ArtifactPageTheme?) -> Void

    var body: some View {
        if let reference = viewerState.reference, let url = viewerState.url {
            ArtifactViewerContent(
                reference: reference,
                url: url,
                externalURL: viewerState.externalURL,
                externalReloadToken: viewerState.reloadToken,
                onTitleChange: onTitleChange,
                onThemeChange: onThemeChange
            )
        }
    }
}
