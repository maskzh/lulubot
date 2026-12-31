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

    /// 按所属连接解析本地路径后查内存缓存（远程文件按连接分目录，跨服务器互不串图）
    func cachedImage(for url: URL, remoteFiles: RemoteFiles) -> NSImage? {
        guard url.isFileURL, let local = remoteFiles.cached(url.path) else { return nil }
        return imageCache.object(forKey: local as NSString)
    }

    func loadImage(for url: URL, maxPixelSize: CGFloat = 640, remoteFiles: RemoteFiles = RemoteFiles()) async -> NSImage? {
        guard url.isFileURL else { return nil }
        if let hit = cachedImage(for: url, remoteFiles: remoteFiles) { return hit }
        guard let path = await remoteFiles.fetch(url)?.path else { return nil }
        let key = path as NSString
        if let hit = imageCache.object(forKey: key) { return hit }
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

/// Markdown 正文内的独立图片块（支持本地文件、远程 https 图片与图片制品，点按由本端按来源预览）
struct InlineMarkdownImageView: View {
    let alt: String
    let url: URL
    let pixelSize: CGSize?

    @State private var localImage: NSImage?
    @State private var artifactImage: NSImage?
    @State private var isHovering = false
    @Environment(\.remoteFiles) private var remoteFiles
    @Environment(\.artifactURLResolver) private var artifactURLResolver
    @Environment(\.artifactMetaProvider) private var artifactMetaProvider
    @Environment(\.artifactServerId) private var artifactServerId

    /// 图片最大显示宽度
    private static let maxWidth: CGFloat = 360
    /// 图片最大显示高度
    private static let maxHeight: CGFloat = 260

    init(alt: String, url: URL, pixelSize: CGSize? = nil) {
        self.alt = alt
        self.url = url
        self.pixelSize = pixelSize
        _localImage = State(initialValue: nil)
    }

    /// 当前 URL 是否为制品引用
    private var artifactReference: ArtifactReference? {
        ArtifactReference.parse(url)
    }

    /// 由镜像元数据驱动的内联图目标引用与版本信息（meta 缺失或版本不存在时为 nil）
    private var artifactResolution: ArtifactInlineImageResolution? {
        guard let ref = artifactReference, let provider = artifactMetaProvider else { return nil }
        return ArtifactInlineImageResolver.resolve(reference: ref, meta: provider(ref.id))
    }

    /// 按所属连接解析的制品 HTTP 地址（由目标版本入口文件驱动）
    private var resolvedArtifactURL: URL? {
        guard let resolution = artifactResolution else { return nil }
        return artifactURLResolver?(resolution.reference)
    }

    /// 制品已删除 / 元数据缺失 / 目标版本不存在时为 true，应停止加载并展示缺失占位
    private var isArtifactMissing: Bool {
        artifactReference != nil && (artifactResolution == nil || resolvedArtifactURL == nil)
    }

    /// 已知宽高时按 ImagePixelSize.fitSize 等比计算占位与展示尺寸，加载前即锁定行高
    private var artifactExpectedDisplaySize: CGSize? {
        guard let pixelSize = artifactResolution?.pixelSize else { return nil }
        return ImagePixelSize.fitSize(pixelSize: pixelSize, maxWidth: Self.maxWidth, maxHeight: Self.maxHeight)
    }

    private func pixelSize(of image: NSImage) -> CGSize {
        if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CGSize(width: cg.width, height: cg.height)
        }
        return image.size
    }

    private func resolvedDisplaySize(loadedImage: NSImage?) -> CGSize? {
        let loadedPixelSize = loadedImage.map(pixelSize(of:))
        if artifactReference != nil {
            if let expected = artifactExpectedDisplaySize { return expected }
            return ImageAttachmentGrid.resolvedSingleDisplaySize(
                premeasuredPixelSize: nil,
                cachedPixelSize: nil,
                loadedImagePixelSize: loadedPixelSize,
                maxWidth: Self.maxWidth,
                maxHeight: Self.maxHeight
            )
        }
        guard url.isFileURL else { return nil }
        return ImageAttachmentGrid.resolvedSingleDisplaySize(
            premeasuredPixelSize: pixelSize,
            cachedPixelSize: MediaMetadataCache.shared.cachedImageSize(for: url),
            loadedImagePixelSize: loadedPixelSize,
            maxWidth: Self.maxWidth,
            maxHeight: Self.maxHeight
        )
    }

    /// 打开当前图片：制品经缓存下载后走 Quick Look，本地 / 远程文件沿用原路径
    private func open() {
        if artifactReference != nil {
            guard let remote = resolvedArtifactURL, let serverId = artifactServerId else { return }
            Task { @MainActor in
                guard let localURL = await ArtifactMediaCache.localURL(for: remote, serverId: serverId) else { return }
                QuickLookPresenter.shared.preview(url: localURL, isLocal: true)
            }
            return
        }
        QuickLookPresenter.shared.preview(url: url, remoteFiles: remoteFiles)
    }

    var body: some View {
        let isArtifact = artifactReference != nil
        let displayedImage = isArtifact
            ? (isArtifactMissing ? nil : artifactImage)
            : (localImage ?? (url.isFileURL ? MediaAssetCache.shared.cachedImage(for: url, remoteFiles: remoteFiles) : nil))
        let displaySize = resolvedDisplaySize(loadedImage: displayedImage)
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Button { open() } label: {
                Group {
                    if isArtifact {
                        if let displayedImage {
                            if let displaySize {
                                Image(nsImage: displayedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: displaySize.width, height: displaySize.height)
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                    .hairlineBorder(
                                        cornerRadius: DS.Radius.lg,
                                        color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                    )
                            } else {
                                Image(nsImage: displayedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                    .hairlineBorder(
                                        cornerRadius: DS.Radius.lg,
                                        color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                    )
                            }
                        } else {
                            artifactPlaceholder(isMissing: isArtifactMissing)
                        }
                    } else if url.isFileURL {
                        // 已知尺寸时图片与占位共用完全相同的精确点尺寸，加载前后行高严格不变
                        if let displayedImage {
                            if let displaySize {
                                Image(nsImage: displayedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: displaySize.width, height: displaySize.height)
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                    .hairlineBorder(
                                        cornerRadius: DS.Radius.lg,
                                        color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                    )
                            } else {
                                Image(nsImage: displayedImage)
                                    .resizable()
                                    .scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                    .hairlineBorder(
                                        cornerRadius: DS.Radius.lg,
                                        color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                    )
                            }
                        } else if let displaySize {
                            Rectangle()
                                .fill(.fill.tertiary)
                                .frame(width: displaySize.width, height: displaySize.height)
                                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                .hairlineBorder(
                                    cornerRadius: DS.Radius.lg,
                                    color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                )
                        } else {
                            placeholder
                        }
                    } else {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let img):
                                img.resizable()
                                    .scaledToFit()
                                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                    .hairlineBorder(
                                        cornerRadius: DS.Radius.lg,
                                        color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
                                    )
                                    .frame(maxWidth: Self.maxWidth, maxHeight: Self.maxHeight, alignment: .leading)
                            case .failure:
                                placeholder
                            default:
                                ProgressView()
                                    .frame(width: 180, height: 120)
                            }
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .nativeContextActions {
                var elements: [MenuElement] = [
                    .action(title: L("打开", "Open"), icon: .systemImage("arrow.up.forward.square")) {
                        open()
                    }
                ]
                if url.isFileURL {
                    elements.append(.action(title: L("在访达中显示", "Reveal in Finder"), icon: .systemImage("folder")) {
                        remoteFiles.reveal(url)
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
        .task(id: "\(artifactServerId ?? "")|\(url.absoluteString)|\(artifactResolution?.reference.canonicalURLString ?? "missing")|\(resolvedArtifactURL?.absoluteString ?? "missing")") {
            if artifactReference != nil {
                artifactImage = nil
                guard !isArtifactMissing, let remote = resolvedArtifactURL, let serverId = artifactServerId else { return }
                if let cached = ArtifactMediaCache.cachedInlineImage(for: remote, serverId: serverId) {
                    guard !Task.isCancelled else { return }
                    artifactImage = NSImage(data: cached.data)
                } else if let loaded = await ArtifactMediaCache.loadInlineImage(for: remote, serverId: serverId) {
                    guard !Task.isCancelled else { return }
                    artifactImage = NSImage(data: loaded.data)
                }
            } else {
                guard url.isFileURL else { return }
                if let cached = MediaAssetCache.shared.cachedImage(for: url, remoteFiles: remoteFiles) {
                    localImage = cached
                } else {
                    localImage = await MediaAssetCache.shared.loadImage(for: url, maxPixelSize: 760, remoteFiles: remoteFiles)
                }
            }
        }
    }

    /// 制品图片加载中 / 元数据缺失时的占位：已知宽高按 fitSize 等比占位，缺失时固定高度占位保持行高稳定
    private func artifactPlaceholder(isMissing: Bool) -> some View {
        let size = artifactExpectedDisplaySize
        return RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
            .fill(.fill.tertiary)
            .frame(width: size?.width ?? Self.maxWidth, height: size?.height ?? DS.Layout.imagePlaceholderHeight)
            .overlay {
                Label(
                    alt.isEmpty ? L("图片", "Image") : alt,
                    systemImage: isMissing ? "photo.badge.exclamationmark" : "photo"
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            .hairlineBorder(
                cornerRadius: DS.Radius.lg,
                color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
            )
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
