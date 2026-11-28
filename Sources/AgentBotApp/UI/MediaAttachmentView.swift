import AVFoundation
import AVKit
import AgentBotCore
import AppKit
import SwiftUI

// MARK: - 异步媒体缩略图与元数据缓存（零主线程 I/O，保障长对话滚动流畅）

@MainActor
final class MediaAssetCache {
    static let shared = MediaAssetCache()

    private let imageCache = NSCache<NSString, NSImage>()
    private var videoThumbnails: [String: VideoPreviewInfo] = [:]

    struct VideoPreviewInfo {
        let thumbnail: NSImage?
        let durationSeconds: Double?
    }

    private init() {
        imageCache.countLimit = 80
    }

    func cachedImage(for url: URL) -> NSImage? {
        imageCache.object(forKey: url.path as NSString)
    }

    func loadImage(for url: URL, maxPixelSize: CGFloat = 640) async -> NSImage? {
        guard url.isFileURL else { return nil }
        let key = url.path as NSString
        if let hit = imageCache.object(forKey: key) { return hit }
        let path = url.path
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
            imageCache.setObject(loaded, forKey: key)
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

    static func fileSubtitle(for url: URL) -> String {
        let ext = url.pathExtension.uppercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let bytes = attrs?[.size] as? Int64
        let sizeText = bytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (ext.isEmpty ? nil : ext, sizeText) {
        case let (e?, s?): return "\(e) · \(s)"
        case let (e?, nil): return e
        case let (nil, s?): return s
        case (nil, nil): return "文件"
        }
    }
}

// MARK: - 统一多模态附件画廊（图片、视频、音频、其他文件；用户消息与 Bot 回复共用）

struct MediaAttachmentGallery: View {
    let items: [MediaReference]
    let alignment: HorizontalAlignment

    @State private var activeLightboxItem: MediaReference?

    private var imageItems: [MediaReference] { items.filter { $0.kind == .image } }
    private var videoItems: [MediaReference] { items.filter { $0.kind == .video } }
    private var audioItems: [MediaReference] { items.filter { $0.kind == .audio } }
    private var fileItems: [MediaReference] { items.filter { $0.kind == .file } }

    var body: some View {
        VStack(alignment: alignment, spacing: 8) {
            if !imageItems.isEmpty {
                imageGrid
            }
            ForEach(videoItems) { item in
                VideoPreviewCard(item: item) { activeLightboxItem = item }
            }
            ForEach(audioItems) { item in
                AudioPlayerCard(item: item)
            }
            if !fileItems.isEmpty {
                FlowLayout(alignment: alignment, spacing: 8) {
                    ForEach(fileItems) { item in
                        FileAttachmentCard(item: item)
                    }
                }
            }
        }
        .sheet(item: $activeLightboxItem) { item in
            MediaLightboxSheet(item: item) { activeLightboxItem = nil }
        }
    }

    @ViewBuilder
    private var imageGrid: some View {
        if imageItems.count == 1, let single = imageItems.first {
            ImageThumbnailCard(item: single, compact: false) { activeLightboxItem = single }
        } else {
            FlowLayout(alignment: alignment, spacing: 6) {
                ForEach(imageItems) { item in
                    ImageThumbnailCard(item: item, compact: true) { activeLightboxItem = item }
                }
            }
        }
    }
}

// MARK: - 图片缩略图卡片 & Markdown 内联图片

private struct ImageThumbnailCard: View {
    let item: MediaReference
    let compact: Bool
    let onTap: () -> Void

    @State private var image: NSImage?
    @State private var isHovering = false

    private var cornerRadius: CGFloat { compact ? 12 : 14 }

    var body: some View {
        Button(action: onTap) {
            Group {
                if let image {
                    if compact {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 132, height: 132)
                            .clipped()
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 280, maxHeight: 210)
                    }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.fill.tertiary)
                        Image(systemName: "photo")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(width: compact ? 132 : 200, height: compact ? 132 : 132)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(isHovering ? 0.22 : 0.10), lineWidth: 0.75)
            }
            .overlay(alignment: .bottomTrailing) {
                if isHovering {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(6)
                        .background(.black.opacity(0.55), in: Circle())
                        .padding(8)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(item.title)
        .contextMenu {
            Button("在默认应用中打开", systemImage: "arrow.up.forward.square") {
                NSWorkspace.shared.open(item.url)
            }
            if item.url.isFileURL {
                Button("在访达中显示", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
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

/// Markdown 正文内的独立图片块（支持本地文件与远程 https 图片，点击弹大图预览）
struct InlineMarkdownImageView: View {
    let alt: String
    let url: URL

    @State private var localImage: NSImage?
    @State private var showLightbox = false
    @State private var isHovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { showLightbox = true } label: {
                Group {
                    if url.isFileURL {
                        if let localImage {
                            Image(nsImage: localImage)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 360, maxHeight: 260)
                        } else {
                            placeholder
                        }
                    } else {
                        AsyncImage(url: url) { phase in
                            switch phase {
                            case .success(let img):
                                img.resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: 360, maxHeight: 260)
                            case .failure:
                                placeholder
                            default:
                                ProgressView()
                                    .frame(width: 180, height: 120)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.primary.opacity(isHovering ? 0.22 : 0.10), lineWidth: 0.75)
                }
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .contextMenu {
                Button("打开", systemImage: "arrow.up.forward.square") { NSWorkspace.shared.open(url) }
                if url.isFileURL {
                    Button("在访达中显示", systemImage: "folder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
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
        .sheet(isPresented: $showLightbox) {
            MediaLightboxSheet(
                item: MediaReference(kind: .image, title: alt.isEmpty ? url.lastPathComponent : alt, url: url),
                onClose: { showLightbox = false }
            )
        }
    }

    private var placeholder: some View {
        HStack(spacing: 6) {
            Image(systemName: "photo")
                .foregroundStyle(.secondary)
            Text(alt.isEmpty ? url.lastPathComponent : alt)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - 视频预览卡片（首帧缩略图 + 磨砂播放按钮 + 时长角标，点击弹出原生 AVKit 播放器）

private struct VideoPreviewCard: View {
    let item: MediaReference
    let onPlay: () -> Void

    @State private var info: MediaAssetCache.VideoPreviewInfo?
    @State private var isHovering = false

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
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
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
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay {
                        Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.75)
                    }
                    .scaleEffect(isHovering ? 1.06 : 1.0)
                    .animation(.snappy(duration: 0.18), value: isHovering)

                VStack {
                    Spacer()
                    HStack(spacing: 6) {
                        Image(systemName: "film")
                            .font(.caption2)
                        Text(item.title)
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        if let duration = info?.durationSeconds {
                            Text(MediaAssetCache.formattedDuration(duration))
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.black.opacity(0.55), in: Capsule())
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
            }
            .frame(width: 264, height: 156)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(isHovering ? 0.24 : 0.12), lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("播放视频", systemImage: "play.fill", action: onPlay)
            Button("在默认应用中打开", systemImage: "arrow.up.forward.square") { NSWorkspace.shared.open(item.url) }
            if item.url.isFileURL {
                Button("在访达中显示", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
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
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("在访达中显示")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(width: 272)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(0.10), lineWidth: 0.75)
        }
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

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                NSWorkspace.shared.open(item.url)
            } label: {
                HStack(spacing: 10) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: item.url.path))
                        .resizable()
                        .scaledToFit()
                        .frame(width: 30, height: 30)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(MediaAssetCache.fileSubtitle(for: item.url))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 4)

            if item.url.isFileURL {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(isHovering ? 1 : 0.45)
                .help("在访达中显示")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(minWidth: 196, maxWidth: 272)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(.primary.opacity(isHovering ? 0.20 : 0.10), lineWidth: 0.75)
        }
        .onHover { isHovering = $0 }
        .help(item.url.path)
        .contextMenu {
            Button("打开文件", systemImage: "arrow.up.forward.square") { NSWorkspace.shared.open(item.url) }
            if item.url.isFileURL {
                Button("在访达中显示", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                }
            }
            Button("拷贝路径", systemImage: "doc.on.doc") { copyToPasteboard(item.url.path) }
        }
    }
}

// MARK: - 原生大图 / 视频播放器 Lightbox 弹窗

private struct MediaLightboxSheet: View {
    let item: MediaReference
    let onClose: () -> Void

    @State private var fullImage: NSImage?
    @State private var videoPlayer: AVPlayer?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if item.url.isFileURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([item.url])
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                            .font(.callout)
                    }
                    .buttonStyle(.borderless)
                }
                Button {
                    NSWorkspace.shared.open(item.url)
                } label: {
                    Label("打开", systemImage: "arrow.up.forward.square")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("关闭 (Esc)")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            ZStack {
                Color(nsColor: .underPageBackgroundColor)
                switch item.kind {
                case .video:
                    if let videoPlayer {
                        VideoPlayer(player: videoPlayer)
                    } else {
                        ProgressView()
                    }
                default:
                    if item.url.isFileURL {
                        if let fullImage {
                            Image(nsImage: fullImage)
                                .resizable()
                                .scaledToFit()
                                .padding(16)
                        } else {
                            ProgressView()
                        }
                    } else {
                        AsyncImage(url: item.url) { phase in
                            switch phase {
                            case .success(let img):
                                img.resizable().scaledToFit().padding(16)
                            case .failure:
                                ContentUnavailableView("无法加载图片", systemImage: "photo")
                            default:
                                ProgressView()
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 720, height: 520)
        .onAppear {
            if item.kind == .video {
                let p = AVPlayer(url: item.url)
                videoPlayer = p
                p.play()
            } else if item.url.isFileURL {
                fullImage = NSImage(contentsOfFile: item.url.path)
            }
        }
        .onDisappear {
            videoPlayer?.pause()
            videoPlayer = nil
        }
    }
}
