import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 支持按 Esc 快捷关闭的 Markdown 预览窗口（与系统 Quick Look 交互习惯一致）
private final class MarkdownPreviewWindow: NSWindow {
    override func cancelOperation(_ sender: Any?) {
        performClose(sender)
    }
}

/// macOS 端 Markdown 文件独立预览窗：
/// - 使用共享 `MarkdownFilePreviewContent`（底层为原生 `MarkdownView` / `TranscriptMarkdownView`）渲染 `.md` 文件
/// - 工具栏提供拷贝原文、在默认应用中打开、在访达中显示及系统 Quick Look 回退
@MainActor
final class MarkdownPreviewWindowController: NSObject, NSToolbarDelegate {
    static let shared = MarkdownPreviewWindowController()

    /// 预览窗口默认尺寸
    private static let defaultSize = NSSize(width: 780, height: 680)
    /// 预览窗口最小尺寸
    private static let minSize = NSSize(width: 440, height: 360)
    /// 窗口位置与尺寸持久化键名
    private static let frameAutosaveName = "LuluBotMarkdownPreviewWindowFrame"
    /// 工具栏标识符
    private static let toolbarIdentifier = NSToolbar.Identifier("LuluBotMarkdownPreviewToolbar")
    /// 工具栏项：拷贝原文
    private static let copyItemID = NSToolbarItem.Identifier("markdownPreview.copy")
    /// 工具栏项：在默认应用中打开
    private static let openExternalItemID = NSToolbarItem.Identifier("markdownPreview.openExternal")
    /// 工具栏项：在访达中显示
    private static let revealItemID = NSToolbarItem.Identifier("markdownPreview.reveal")

    @Observable
    fileprivate final class ViewerState {
        var title = ""
        var markdown = ""
        var localURL: URL?
        var originalURL: URL?
        /// 所属连接的远程文件管理器（打开 / 访达定位都走它）
        var remoteFiles: RemoteFiles

        @MainActor
        init(remoteFiles: RemoteFiles = RemoteFiles()) {
            self.remoteFiles = remoteFiles
        }
    }

    private let viewerState = ViewerState()
    private var window: NSWindow?

    private override init() {
        super.init()
    }

    func open(title: String, markdown: String, localURL: URL, originalURL: URL, remoteFiles: RemoteFiles) {
        viewerState.title = title
        viewerState.markdown = markdown
        viewerState.localURL = localURL
        viewerState.originalURL = originalURL
        viewerState.remoteFiles = remoteFiles

        let targetWindow = ensureWindow()
        targetWindow.title = title
        targetWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window { return existing }

        let rootView = MarkdownPreviewWindowHostView(viewerState: viewerState)
        let hosting = NSHostingView(rootView: rootView)

        let created = MarkdownPreviewWindow(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        created.minSize = Self.minSize
        created.isReleasedWhenClosed = false
        created.collectionBehavior = [.moveToActiveSpace, .managed, .fullScreenAuxiliary]
        created.toolbarStyle = .unified

        let toolbar = NSToolbar(identifier: Self.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        created.toolbar = toolbar

        created.center()
        created.setFrameAutosaveName(Self.frameAutosaveName)
        created.contentView = hosting
        window = created
        return created
    }

    @objc private func handleCopy() {
        copyToPasteboard(viewerState.markdown)
    }

    @objc private func handleOpenExternal() {
        guard let url = viewerState.originalURL ?? viewerState.localURL else { return }
        viewerState.remoteFiles.open(url)
    }

    @objc private func handleReveal() {
        guard let url = viewerState.originalURL ?? viewerState.localURL else { return }
        viewerState.remoteFiles.reveal(url)
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, Self.copyItemID, Self.revealItemID, Self.openExternalItemID]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        switch itemIdentifier {
        case Self.copyItemID:
            item.label = L("拷贝原文", "Copy Markdown")
            item.toolTip = L("拷贝 Markdown 原文", "Copy Markdown Source")
            item.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(handleCopy)
        case Self.revealItemID:
            item.label = L("在访达中显示", "Reveal in Finder")
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "folder", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(handleReveal)
        case Self.openExternalItemID:
            item.label = L("在默认应用中打开", "Open in Default App")
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: "arrow.up.forward.square", accessibilityDescription: item.label)
            item.target = self
            item.action = #selector(handleOpenExternal)
        default:
            return nil
        }
        return item
    }
}

private struct MarkdownPreviewWindowHostView: View {
    let viewerState: MarkdownPreviewWindowController.ViewerState

    var body: some View {
        MarkdownFilePreviewContent(markdown: viewerState.markdown)
            .environment(\.remoteFiles, viewerState.remoteFiles)
            .environment(\.openURL, OpenURLAction { url in
                QuickLookPresenter.shared.preview(url: url, remoteFiles: viewerState.remoteFiles)
                return .handled
            })
            .background(Color(nsColor: .textBackgroundColor))
    }
}
