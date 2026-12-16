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

    private override init() {
        super.init()
    }

    /// 本地 Markdown 文件用原生 MarkdownView 预览，其余本地文件走系统 Quick Look，网页交由默认浏览器
    func preview(url: URL, isLocal: Bool = false, sourceScreenRect: CGRect? = nil, onMissing: (() -> Void)? = nil) {
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            NSWorkspace.shared.open(url)
        case .markdownPreview:
            previewMarkdownFile(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect, onMissing: onMissing)
        case .systemQuickLook:
            previewWithSystemQuickLook(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect, onMissing: onMissing)
        }
    }

    private func previewMarkdownFile(url: URL, isLocal: Bool, sourceScreenRect: CGRect?, onMissing: (() -> Void)? = nil) {
        if url.isFileURL, RemoteFiles.shared.isRemote, !isLocal {
            Task { @MainActor [weak self] in
                switch await RemoteFiles.shared.fetchForPresentation(url) {
                case .ready(let local):
                    self?.openLoadedMarkdown(localURL: local, originalURL: url, sourceScreenRect: sourceScreenRect)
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
        openLoadedMarkdown(localURL: url, originalURL: url, sourceScreenRect: sourceScreenRect)
    }

    /// 后台读取 Markdown 正文并打开独立预览窗；超大或非 UTF-8 文件自动回退系统 Quick Look
    private func openLoadedMarkdown(localURL: URL, originalURL: URL, sourceScreenRect: CGRect?) {
        Task { @MainActor [weak self] in
            let text = await Task.detached(priority: .userInitiated) {
                MediaPreviewRouter.loadMarkdownPreviewText(at: localURL)
            }.value
            guard let self else { return }
            guard let text else {
                self.previewWithSystemQuickLook(url: localURL, isLocal: true, sourceScreenRect: sourceScreenRect)
                return
            }
            let title = originalURL.lastPathComponent.isEmpty ? localURL.lastPathComponent : originalURL.lastPathComponent
            MarkdownPreviewWindowController.shared.open(title: title, markdown: text, localURL: localURL, originalURL: originalURL)
        }
    }

    private func previewWithSystemQuickLook(url: URL, isLocal: Bool, sourceScreenRect: CGRect?, onMissing: (() -> Void)? = nil) {
        // 远程时先下载到本机（统一由 RemoteFiles 管理取消与顶部加载交互）
        if url.isFileURL, RemoteFiles.shared.isRemote, !isLocal {
            Task { @MainActor [weak self] in
                switch await RemoteFiles.shared.fetchForPresentation(url) {
                case .ready(let local):
                    self?.previewWithSystemQuickLook(url: local, isLocal: true, sourceScreenRect: sourceScreenRect)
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

// MARK: - 异步媒体缩略图与元数据缓存（零主线程 I/O，保障长对话滚动流畅）

@MainActor
final class MediaAssetCache {
    static let shared = MediaAssetCache()

    private let imageCache = NSCache<NSString, NSImage>()

    /// 缩略图缓存的解码字节上限（按像素字节计费，避免大量截图时无上限增长）
    private static let imageCacheByteLimit = 48 * 1024 * 1024

    private init() {
        imageCache.totalCostLimit = Self.imageCacheByteLimit
    }

    func cachedImage(for url: URL) -> NSImage? {
        imageCache.object(forKey: url.path as NSString)
    }

    func loadImage(for url: URL, maxPixelSize: CGFloat = 640) async -> NSImage? {
        guard url.isFileURL else { return nil }
        let key = url.path as NSString
        if let hit = imageCache.object(forKey: key) { return hit }
        guard let path = await RemoteFiles.shared.fetch(url)?.path else { return nil }
        let loaded: NSImage? = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: path),
                  let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            }
            return NSImage(contentsOfFile: path)
        }.value
        if let loaded {
            let cost = loaded.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 0
            imageCache.setObject(loaded, forKey: key, cost: cost)
            if MediaMetadataCache.shared.cachedImageSize(for: url) == nil {
                MediaMetadataCache.shared.storeImageSize(loaded.size, forPath: url.path)
            }
        }
        return loaded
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

    private var imageItems: [MediaReference] { items.filter { $0.kind == .image } }
    /// 图片以外的本地文件（视频、音频、文档等）都用文件卡片
    private var fileItems: [MediaReference] { items.filter { $0.kind != .image && $0.kind != .url } }

    var body: some View {
        VStack(alignment: alignment, spacing: DS.Spacing.md) {
            if !imageItems.isEmpty {
                imageGrid
            }
            if !fileItems.isEmpty {
                FileAttachmentList(items: fileItems, subtitles: fileSubtitles) { item in
                    QuickLookPresenter.shared.preview(url: item.url)
                }
            }
        }
    }

    private var imageGrid: some View {
        ImageAttachmentGrid(items: imageItems, alignment: alignment, pixelSizes: imagePixelSizes) { item in
            QuickLookPresenter.shared.preview(url: item.url)
        }
    }
}

/// Markdown 正文内的独立图片块（支持本地文件与远程 https 图片，点按交由系统默认应用打开）
struct InlineMarkdownImageView: View {
    let alt: String
    let url: URL
    let pixelSize: CGSize?

    @State private var localImage: NSImage?
    @State private var isHovering = false

    /// 图片最大显示宽度
    private static let maxWidth: CGFloat = 360
    /// 图片最大显示高度
    private static let maxHeight: CGFloat = 260

    init(alt: String, url: URL, pixelSize: CGSize? = nil) {
        self.alt = alt
        self.url = url
        self.pixelSize = pixelSize
        // 首帧就用内存缓存，已加载过的图片不再先闪一帧占位
        _localImage = State(initialValue: url.isFileURL ? MediaAssetCache.shared.cachedImage(for: url) : nil)
    }

    private var resolvedDisplaySize: CGSize? {
        guard url.isFileURL else { return nil }
        let raw = pixelSize ?? MediaMetadataCache.shared.cachedImageSize(for: url)
        return raw.map { ImagePixelSize.fitSize(pixelSize: $0, maxWidth: Self.maxWidth, maxHeight: Self.maxHeight) }
    }

    var body: some View {
        let displaySize = resolvedDisplaySize
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Button { QuickLookPresenter.shared.preview(url: url) } label: {
                Group {
                    if url.isFileURL {
                        // 已知尺寸时图片与占位共用完全相同的精确点尺寸，加载前后行高严格不变
                        if let localImage {
                            if let displaySize {
                                Image(nsImage: localImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: displaySize.width, height: displaySize.height)
                            } else {
                                Image(nsImage: localImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: Self.maxWidth, maxHeight: Self.maxHeight)
                            }
                        } else if let displaySize {
                            Rectangle()
                                .fill(.fill.tertiary)
                                .frame(width: displaySize.width, height: displaySize.height)
                        } else {
                            placeholder
                        }
                    } else {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let img):
                                img.resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: Self.maxWidth, maxHeight: Self.maxHeight)
                            case .failure:
                                placeholder
                            default:
                                ProgressView()
                                    .frame(width: 180, height: 120)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                .hairlineBorder(
                    cornerRadius: DS.Radius.lg,
                    color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                )
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .nativeContextActions {
                var elements: [MenuElement] = [
                    .action(title: L("打开", "Open"), icon: .systemImage("arrow.up.forward.square")) {
                        RemoteFiles.shared.open(url)
                    }
                ]
                if url.isFileURL {
                    elements.append(.action(title: L("在访达中显示", "Reveal in Finder"), icon: .systemImage("folder")) {
                        RemoteFiles.shared.reveal(url)
                    })
                }
                return MenuModel(elements: elements)
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .task(id: url) {
            guard url.isFileURL else { return }
            if let cached = MediaAssetCache.shared.cachedImage(for: url) {
                localImage = cached
            } else {
                localImage = await MediaAssetCache.shared.loadImage(for: url, maxPixelSize: 760)
            }
        }
    }

    private var placeholder: some View {
        HStack(spacing: DS.Spacing.sm) {
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
            Text(alt.isEmpty ? url.lastPathComponent : alt)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.lg)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
    }
}
