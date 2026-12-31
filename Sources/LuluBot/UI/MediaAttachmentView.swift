import LuluBotClient
import LuluBotCore
import AppKit
import QuickLookUI
import LuluBotDesign
import SwiftUI

// MARK: - macOS 官方快速查看（QLPreviewPanel）

/// 统一媒体预览分发器：本地文件（含图片）走系统 Quick Look，网页交由默认浏览器
@MainActor
final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()

    private var previewURL: URL?
    private var anchorScreenRect: CGRect?
    /// 持有当前系统分享菜单（NSSharingServicePicker 需外部强引用直至菜单结束）
    private var sharingPicker: NSSharingServicePicker?

    private override init() {
        super.init()
    }

    /// 本地 Markdown 文件用原生 MarkdownView 预览，其余本地文件走系统 Quick Look，网页交由默认浏览器
    func preview(
        url: URL,
        isLocal: Bool = false,
        sourceScreenRect: CGRect? = nil,
        remoteFiles: RemoteFiles = RemoteFiles(),
        onMissing: (() -> Void)? = nil
    ) {
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            NSWorkspace.shared.open(url)
        case .markdownPreview:
            previewMarkdownFile(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles, onMissing: onMissing)
        case .systemShare:
            presentSystemShare(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles, onMissing: onMissing)
        case .imagePreview, .systemQuickLook:
            previewWithSystemQuickLook(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles, onMissing: onMissing)
        }
    }

    /// 文本类大文件（超过 1 MiB）走系统分享 / 用其他应用打开，与 iOS 文件预览路由对齐
    private func presentSystemShare(
        url: URL,
        isLocal: Bool,
        sourceScreenRect: CGRect?,
        remoteFiles: RemoteFiles,
        onMissing: (() -> Void)? = nil
    ) {
        if url.isFileURL, remoteFiles.isRemote, !isLocal {
            Task { @MainActor [weak self] in
                switch await remoteFiles.fetchForPresentation(url) {
                case .ready(let local):
                    self?.presentSharePicker(url: local, sourceScreenRect: sourceScreenRect)
                case .cancelled:
                    break
                case .failed:
                    onMissing?()
                }
            }
            return
        }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSWorkspace.shared.open(url)
            return
        }
        presentSharePicker(url: url, sourceScreenRect: sourceScreenRect)
    }

    /// 在锚点所在窗口弹出系统分享菜单；找不到可用窗口时回退用默认应用打开
    private func presentSharePicker(url: URL, sourceScreenRect: CGRect?) {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }),
              let contentView = window.contentView else {
            NSWorkspace.shared.open(url)
            return
        }
        let rectInContent: CGRect
        if let sourceScreenRect {
            let inWindow = window.convertFromScreen(sourceScreenRect)
            rectInContent = contentView.convert(inWindow, from: nil)
        } else {
            rectInContent = CGRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
        }
        let picker = NSSharingServicePicker(items: [url])
        sharingPicker = picker
        picker.show(relativeTo: rectInContent, of: contentView, preferredEdge: .minY)
    }

    /// 远程文件下载完成后按本地文件真实大小重新路由：超过 1 MiB 的文本类文件走系统分享，其余继续 Quick Look
    private func previewLoadedFile(url: URL, sourceScreenRect: CGRect?, remoteFiles: RemoteFiles) {
        if MediaPreviewRouter.route(for: url) == .systemShare {
            presentSharePicker(url: url, sourceScreenRect: sourceScreenRect)
        } else {
            previewWithSystemQuickLook(url: url, isLocal: true, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles)
        }
    }

    private func previewMarkdownFile(
        url: URL,
        isLocal: Bool,
        sourceScreenRect: CGRect?,
        remoteFiles: RemoteFiles,
        onMissing: (() -> Void)? = nil
    ) {
        if url.isFileURL, remoteFiles.isRemote, !isLocal {
            Task { @MainActor [weak self] in
                switch await remoteFiles.fetchForPresentation(url) {
                case .ready(let local):
                    self?.openLoadedMarkdown(localURL: local, originalURL: url, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles)
                case .cancelled:
                    break
                case .failed:
                    onMissing?()
                }
            }
            return
        }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSWorkspace.shared.open(url)
            return
        }
        openLoadedMarkdown(localURL: url, originalURL: url, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles)
    }

    /// 后台读取 Markdown 正文并打开独立预览窗；超大或非 UTF-8 文件自动回退系统 Quick Look
    private func openLoadedMarkdown(localURL: URL, originalURL: URL, sourceScreenRect: CGRect?, remoteFiles: RemoteFiles) {
        Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                MediaPreviewRouter.loadMarkdownPreviewText(at: localURL)
            }.value
            guard let self else { return }
            guard let text else {
                self.previewWithSystemQuickLook(url: localURL, isLocal: true, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles)
                return
            }
            let title = originalURL.lastPathComponent.isEmpty ? localURL.lastPathComponent : originalURL.lastPathComponent
            MarkdownPreviewWindowController.shared.open(
                title: title, markdown: text, localURL: localURL, originalURL: originalURL, remoteFiles: remoteFiles
            )
        }
    }

    private func previewWithSystemQuickLook(
        url: URL,
        isLocal: Bool,
        sourceScreenRect: CGRect?,
        remoteFiles: RemoteFiles,
        onMissing: (() -> Void)? = nil
    ) {
        // 远程时先下载到本机（统一由 RemoteFiles 管理取消与顶部加载交互）
        if url.isFileURL, remoteFiles.isRemote, !isLocal {
            Task { @MainActor [weak self] in
                switch await remoteFiles.fetchForPresentation(url) {
                case .ready(let local):
                    self?.previewLoadedFile(url: local, sourceScreenRect: sourceScreenRect, remoteFiles: remoteFiles)
                case .cancelled:
                    break
                case .failed:
                    onMissing?()
                }
            }
            return
        }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            NSWorkspace.shared.open(url)
            return
        }
        previewURL = url
        anchorScreenRect = sourceScreenRect
        guard let panel = QLPreviewPanel.shared() else {
            NSWorkspace.shared.open(url)
            return
        }
        if !NSApp.isActive {
            NSApp.activate()
        }
        panel.dataSource = self
        panel.delegate = self
        // 先刷新数据再前置面板，避免切换文件时闪一帧旧内容
        panel.reloadData()
        if !panel.isVisible {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFront(nil)
        }
    }

    func attach(to panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
    }

    func detach(from panel: QLPreviewPanel) {
        if panel.dataSource === self {
            panel.dataSource = nil
        }
        if panel.delegate === self {
            panel.delegate = nil
        }
    }

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURL != nil ? 1 : 0 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURL as NSURL? }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        MainActor.assumeIsolated { anchorScreenRect ?? .zero }
    }
}

// MARK: - 统一多模态附件画廊（Bot 回复附件展示；点击一律调起 macOS 官方 Quick Look 预览）

struct MediaAttachmentGallery: View, Equatable {
    let items: [MediaReference]
    let alignment: HorizontalAlignment
    var imagePixelSizes: [String: CGSize] = [:]
    var fileSubtitles: [String: String] = [:]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.items == rhs.items
            && lhs.alignment == rhs.alignment
            && lhs.imagePixelSizes == rhs.imagePixelSizes
            && lhs.fileSubtitles == rhs.fileSubtitles
    }

    @Environment(\.remoteFiles) private var remoteFiles

    private var imageItems: [MediaReference] { items.filter { $0.kind == .image } }
    /// 图片以外的本地文件（视频、音频、文档等）都用文件卡片
    private var fileItems: [MediaReference] { items.filter { $0.kind != .image && $0.kind != .url && $0.url.isFileURL } }
    /// 非本地文件的网页链接
    private var linkItems: [MediaReference] { items.filter { $0.kind == .url || ($0.kind != .image && !$0.url.isFileURL) } }

    var body: some View {
        VStack(alignment: alignment, spacing: DS.Spacing.md) {
            if !imageItems.isEmpty {
                imageGrid
            }
            if !fileItems.isEmpty {
                FileAttachmentList(items: fileItems, subtitles: fileSubtitles) { item in
                    QuickLookPresenter.shared.preview(url: item.url, remoteFiles: remoteFiles)
                }
            }
            if !linkItems.isEmpty {
                URLAttachmentList(items: linkItems, alignment: alignment)
            }
        }
    }

    private var imageGrid: some View {
        ImageAttachmentGrid(items: imageItems, alignment: alignment, pixelSizes: imagePixelSizes) { item in
            QuickLookPresenter.shared.preview(url: item.url, remoteFiles: remoteFiles)
        }
    }
}
