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
    private var remoteFetchTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    /// 本地文件（含图片）走系统 Quick Look，网页交由默认浏览器
    func preview(url: URL, isLocal: Bool = false, sourceScreenRect: CGRect? = nil) {
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            NSWorkspace.shared.open(url)
        case .inProcessImage, .systemQuickLook:
            previewWithSystemQuickLook(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect)
        }
    }

    private func previewWithSystemQuickLook(url: URL, isLocal: Bool, sourceScreenRect: CGRect?) {
        // 远程时先下载到本机（取消前一次未完成下载，避免连点乱序弹出）
        if url.isFileURL, RemoteFiles.shared.isRemote, !isLocal {
            if let cached = RemoteFiles.shared.cached(url.path) {
                previewWithSystemQuickLook(url: URL(fileURLWithPath: cached), isLocal: true, sourceScreenRect: sourceScreenRect)
                return
            }
            remoteFetchTask?.cancel()
            remoteFetchTask = Task { @MainActor [weak self] in
                guard let local = await RemoteFiles.shared.fetch(url), !Task.isCancelled else { return }
                self?.previewWithSystemQuickLook(url: local, isLocal: true, sourceScreenRect: sourceScreenRect)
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

    private var imageItems: [MediaReference] { items.filter { $0.kind == .image } }
    private var videoItems: [MediaReference] { items.filter { $0.kind == .video } }
    private var audioItems: [MediaReference] { items.filter { $0.kind == .audio } }
    private var fileItems: [MediaReference] { items.filter { $0.kind == .file } }

    var body: some View {
        VStack(alignment: alignment, spacing: DS.Spacing.md) {
            if !imageItems.isEmpty {
                imageGrid
            }
            ForEach(videoItems) { item in
                VideoPreviewCard(item: item) { QuickLookPresenter.shared.preview(url: item.url) }
            }
            // 音频交给系统预览播放
            ForEach(audioItems) { item in
                FileAttachmentCard(item: item) { QuickLookPresenter.shared.preview(url: item.url) }
            }
            if !fileItems.isEmpty {
                FlowLayout(alignment: alignment, spacing: DS.Spacing.md) {
                    ForEach(fileItems) { item in
                        FileAttachmentCard(item: item, subtitle: fileSubtitles[item.url.path]) {
                            QuickLookPresenter.shared.preview(url: item.url)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var imageGrid: some View {
        if imageItems.count == 1, let single = imageItems.first {
            ImageThumbnailCard(
                item: single,
                compact: false,
                pixelSize: imagePixelSizes[single.url.path]
            ) { QuickLookPresenter.shared.preview(url: single.url) }
        } else {
            FlowLayout(alignment: alignment, spacing: DS.Spacing.sm) {
                ForEach(imageItems) { item in
                    ImageThumbnailCard(
                        item: item,
                        compact: true,
                        pixelSize: imagePixelSizes[item.url.path]
                    ) { QuickLookPresenter.shared.preview(url: item.url) }
                }
            }
        }
    }
}

// MARK: - 图片缩略图卡片 & Markdown 内联图片

private struct ImageThumbnailCard: View {
    let item: MediaReference
    let compact: Bool
    let pixelSize: CGSize?
    let onTap: () -> Void

    @State private var image: NSImage?
    @State private var isHovering = false

    /// 紧凑多图缩略边长
    private static let compactSize: CGFloat = 132
    /// 单图最大显示宽度与高度
    private static let singleMaxWidth: CGFloat = 280
    private static let singleMaxHeight: CGFloat = 210
    /// 尺寸未知时的兜底占位尺寸
    private static let fallbackSingleWidth: CGFloat = 200
    private static let fallbackSingleHeight: CGFloat = 132

    private var cornerRadius: CGFloat { compact ? DS.Radius.lg : DS.Radius.xl }

    init(item: MediaReference, compact: Bool, pixelSize: CGSize? = nil, onTap: @escaping () -> Void) {
        self.item = item
        self.compact = compact
        self.pixelSize = pixelSize
        self.onTap = onTap
        // 首帧直接命中内存缩略图缓存，滚动复用不再闪占位
        _image = State(initialValue: item.url.isFileURL ? MediaAssetCache.shared.cachedImage(for: item.url) : nil)
    }

    private var resolvedSingleSize: CGSize? {
        guard !compact else { return nil }
        let raw = pixelSize ?? MediaMetadataCache.shared.cachedImageSize(for: item.url)
        return raw.map { ImagePixelSize.fitSize(pixelSize: $0, maxWidth: Self.singleMaxWidth, maxHeight: Self.singleMaxHeight) }
    }

    var body: some View {
        let singleSize = resolvedSingleSize
        Button(action: onTap) {
            Group {
                if let image {
                    if compact {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: Self.compactSize, height: Self.compactSize)
                            .clipped()
                    } else if let singleSize {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(width: singleSize.width, height: singleSize.height)
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: Self.singleMaxWidth, maxHeight: Self.singleMaxHeight)
                    }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.fill.tertiary)
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(
                        width: compact ? Self.compactSize : (singleSize?.width ?? Self.fallbackSingleWidth),
                        height: compact ? Self.compactSize : (singleSize?.height ?? Self.fallbackSingleHeight)
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // scaledToFill 溢出部分虽被裁掉但仍可点，会盖住相邻缩略图：命中区域限定在卡片内
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .hairlineBorder(
                cornerRadius: cornerRadius,
                color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
            )
            .overlay(alignment: .bottomTrailing) {
                if isHovering {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(DS.Spacing.md)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(item.title)
        .contextMenu {
            Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") {
                RemoteFiles.shared.open(item.url)
            }
            if item.url.isFileURL {
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                    RemoteFiles.shared.reveal(item.url)
                }
            }
        }
        .task(id: item.url) {
            if let cached = MediaAssetCache.shared.cachedImage(for: item.url) {
                image = cached
            } else {
                image = await MediaAssetCache.shared.loadImage(for: item.url, maxPixelSize: compact ? 360 : 640)
            }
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
            .contextMenu {
                Button(L("打开", "Open"), systemImage: "arrow.up.forward.square") { RemoteFiles.shared.open(url) }
                if url.isFileURL {
                    Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                        RemoteFiles.shared.reveal(url)
                    }
                }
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
