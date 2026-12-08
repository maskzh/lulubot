import AVFoundation
import LuluBotClient
import LuluBotCore
import AppKit
import QuickLookUI
import LuluBotDesign
import SwiftUI

// MARK: - macOS 官方快速查看（QLPreviewPanel）

/// 统一媒体预览分发器：静态图片走进程内原生预览（零 XPC 冷启动与主窗口失活闪烁），其余文件走系统 Quick Look
@MainActor
final class QuickLookPresenter: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLookPresenter()

    private var previewURL: URL?
    private var anchorScreenRect: CGRect?
    private var remoteFetchTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    /// 按文件类型路由预览：静态图片走进程内查看器，其他本地文件走系统 Quick Look，网页交由默认浏览器
    func preview(url: URL, isLocal: Bool = false, sourceScreenRect: CGRect? = nil) {
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            NSWorkspace.shared.open(url)
            return
        case .inProcessImage:
            remoteFetchTask?.cancel()
            remoteFetchTask = nil
            if QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible {
                panel.orderOut(nil)
            }
            ImagePreviewPresenter.shared.preview(url: url, isLocal: isLocal, sourceScreenRect: sourceScreenRect)
            return
        case .systemQuickLook:
            ImagePreviewPresenter.shared.dismiss(animated: false)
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
    private var videoThumbnails: [String: VideoPreviewInfo] = [:]
    private var fileIconCache: [String: NSImage] = [:]

    struct VideoPreviewInfo {
        let thumbnail: NSImage?
        let durationSeconds: Double?
    }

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

    func cachedVideoInfo(for url: URL) -> VideoPreviewInfo? {
        videoThumbnails[url.path]
    }

    func loadVideoInfo(for url: URL) async -> VideoPreviewInfo {
        if let hit = videoThumbnails[url.path] { return hit }
        let info: VideoPreviewInfo = await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let duration = try? await asset.load(.duration)
            let seconds: Double? = duration.flatMap { d in
                let s = CMTimeGetSeconds(d)
                return (s.isFinite && s > 0) ? s : nil
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 640, height: 640)
            let sampleTime = CMTime(seconds: min(0.5, (seconds ?? 0) * 0.1), preferredTimescale: 600)
            let cgImage = try? await generator.image(at: sampleTime).image
            let nsImage = cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            return VideoPreviewInfo(thumbnail: nsImage, durationSeconds: seconds)
        }.value
        videoThumbnails[url.path] = info
        return info
    }

    static func formattedDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%d:%02d", mins, secs)
    }

    func fileIcon(for path: String) -> NSImage {
        if let cached = fileIconCache[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        fileIconCache[path] = icon
        return icon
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
            ForEach(audioItems) { item in
                AudioPlayerCard(item: item)
            }
            if !fileItems.isEmpty {
                FlowLayout(alignment: alignment, spacing: DS.Spacing.md) {
                    ForEach(fileItems) { item in
                        FileAttachmentCard(item: item, precomputedSubtitle: fileSubtitles[item.url.path])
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

// MARK: - 视频预览卡片（首帧缩略图 + Liquid Glass 播放按钮 + 时长角标，点按交由系统默认播放器打开）

private struct VideoPreviewCard: View {
    let item: MediaReference
    let onPlay: () -> Void

    @State private var info: MediaAssetCache.VideoPreviewInfo?
    @State private var isHovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: onPlay) {
            ZStack {
                if let thumb = info?.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 264, height: 156)
                        .clipped()
                } else {
                    RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous)
                        .fill(.fill.tertiary)
                        .frame(width: 264, height: 156)
                }

                // 柔和暗角便于辨识底部文件名与播放键
                LinearGradient(
                    colors: [.clear, .black.opacity(0.45)],
                    startPoint: .center,
                    endPoint: .bottom
                )

                Image(systemName: "play.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .scaleEffect(isHovering && !reduceMotion ? 1.06 : 1.0)
                    .animation(DS.Motion.resolve(DS.Motion.quick, reduceMotion: reduceMotion), value: isHovering)

                VStack {
                    Spacer()
                    HStack(spacing: DS.Spacing.sm) {
                        Image(systemName: "film")
                            .font(.caption2)
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: DS.Spacing.xs)
                        if let duration = info?.durationSeconds {
                            Text(MediaAssetCache.formattedDuration(duration))
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .padding(.horizontal, DS.Spacing.sm)
                                .padding(.vertical, DS.Spacing.xxs)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.bottom, DS.Spacing.md)
                }
            }
            .frame(width: 264, height: 156)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous))
            .hairlineBorder(
                cornerRadius: DS.Radius.xl,
                color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.controlBorder
            )
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square", action: onPlay)
            if item.url.isFileURL {
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                    RemoteFiles.shared.reveal(item.url)
                }
            }
        }
        .task(id: item.url) {
            if let cached = MediaAssetCache.shared.cachedVideoInfo(for: item.url) {
                info = cached
            } else {
                info = await MediaAssetCache.shared.loadVideoInfo(for: item.url)
            }
        }
    }
}

// MARK: - 音频内联播放卡片

private struct AudioPlayerCard: View {
    let item: MediaReference

    @State private var player: AVPlayer?
    @State private var isPlaying = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isHovering = false
    @State private var timeObserver: Any?

    var body: some View {
        HStack(spacing: 10) {
            Button(action: togglePlayback) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.orange.gradient, in: Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                GeometryReader { proxy in
                    let ratio = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.primary.opacity(0.12))
                        Capsule()
                            .fill(Color.orange)
                            .frame(width: max(0, proxy.size.width * ratio))
                    }
                }
                .frame(height: 4)

                HStack {
                    Text(MediaAssetCache.formattedDuration(currentTime))
                    Spacer()
                    if duration > 0 {
                        Text(MediaAssetCache.formattedDuration(duration))
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if isHovering, item.url.isFileURL {
                Button {
                    RemoteFiles.shared.reveal(item.url)
                } label: {
                    Image(systemName: "folder")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .help(L("在访达中显示", "Reveal in Finder"))
            }
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, 9)
        .frame(width: 272)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg)
        .onHover { isHovering = $0 }
        .task(id: item.url) {
            let asset = AVURLAsset(url: item.url)
            if let d = try? await asset.load(.duration) {
                let s = CMTimeGetSeconds(d)
                if s.isFinite && s > 0 { duration = s }
            }
        }
        .onDisappear { tearDownPlayer() }
    }

    private func togglePlayback() {
        if isPlaying {
            player?.pause()
            isPlaying = false
            return
        }
        if player == nil {
            let p = AVPlayer(url: item.url)
            timeObserver = p.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
                queue: .main
            ) { time in
                let secs = CMTimeGetSeconds(time)
                Task { @MainActor in
                    if secs.isFinite { currentTime = secs }
                    if duration > 0, secs >= duration - 0.15 {
                        isPlaying = false
                        currentTime = 0
                        p.seek(to: .zero)
                    }
                }
            }
            player = p
        }
        player?.play()
        isPlaying = true
    }

    private func tearDownPlayer() {
        player?.pause()
        if let obs = timeObserver {
            player?.removeTimeObserver(obs)
            timeObserver = nil
        }
        player = nil
        isPlaying = false
    }
}

// MARK: - 通用文件卡片（PDF / 文档 / 代码 / 压缩包等，使用系统原生文件图标）

private struct FileAttachmentCard: View {
    let item: MediaReference
    var precomputedSubtitle: String? = nil

    @State private var isHovering = false

    private var fallbackSubtitle: String {
        let ext = item.url.pathExtension.uppercased()
        return ext.isEmpty ? L("文件", "File") : ext
    }

    var body: some View {
        HStack(spacing: 10) {
            Button {
                QuickLookPresenter.shared.preview(url: item.url)
            } label: {
                HStack(spacing: 10) {
                    Image(nsImage: MediaAssetCache.shared.fileIcon(for: item.url.path))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(precomputedSubtitle ?? MediaMetadataCache.shared.cachedFileSubtitle(for: item.url) ?? fallbackSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if item.url.isFileURL {
                Button {
                    RemoteFiles.shared.reveal(item.url)
                } label: {
                    Image(systemName: "folder")
                        .font(.subheadline)
                        .frame(width: 24, height: 24)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .opacity(isHovering ? 1 : 0.45)
                .help(L("在访达中显示", "Reveal in Finder"))
            }
        }
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.vertical, DS.Spacing.md)
        .frame(minWidth: 196, maxWidth: 272)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(
            cornerRadius: DS.Radius.lg,
            color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
        )
        .onHover { isHovering = $0 }
        .help(item.url.path)
        .contextMenu {
            Button(L("快速查看", "Quick Look"), systemImage: "eye") { QuickLookPresenter.shared.preview(url: item.url) }
            Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") { RemoteFiles.shared.open(item.url) }
            if item.url.isFileURL {
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") {
                    RemoteFiles.shared.reveal(item.url)
                }
            }
            Button(L("拷贝路径", "Copy Path"), systemImage: "doc.on.doc") { copyToPasteboard(item.url.path) }
        }
    }
}
