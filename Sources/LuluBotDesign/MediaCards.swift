import AVFoundation
import LuluBotClient
import LuluBotCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 回复里的视频 / 文件附件卡片（Mac 与 iOS 共用，音频用文件卡片）：
// 远程文件经 `RemoteFiles` 下载后再读；点卡片预览由各端注入（Mac Quick Look、iOS 下载后系统预览），
// 「在默认应用中打开 / 在访达中显示」只在注入了 `fileLocationActions` 的 Mac 上出现。

#if canImport(UIKit)
public typealias MediaPlatformImage = UIImage
#elseif canImport(AppKit)
public typealias MediaPlatformImage = NSImage
#endif

private extension Image {
    init(mediaImage: MediaPlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: mediaImage)
        #else
        self.init(nsImage: mediaImage)
        #endif
    }
}

/// 视频首帧与时长缓存：只读本机已有的文件（远程视频不为缩略图整段下载）
@MainActor
private final class VideoInfoCache {
    static let shared = VideoInfoCache()

    struct Info {
        let thumbnail: MediaPlatformImage?
        let durationSeconds: Double?
    }

    /// 缩略图最长边（像素）
    private static let thumbnailMaxPixel: CGFloat = 640
    /// 取帧时间点上限（秒），避开片头黑场
    private static let sampleSecondsCap: Double = 0.5
    private var infos: [String: Info] = [:]

    func cached(_ url: URL) -> Info? { infos[url.path] }

    func load(_ url: URL) async -> Info? {
        if let hit = infos[url.path] { return hit }
        guard let localPath = RemoteFiles.shared.cached(url.path) else { return nil }
        let localURL = URL(fileURLWithPath: localPath)
        let maxPixel = Self.thumbnailMaxPixel
        let sampleCap = Self.sampleSecondsCap
        let info = await Task.detached(priority: .utility) { () -> Info in
            let asset = AVURLAsset(url: localURL)
            let seconds = await mediaDurationSeconds(asset)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
            let time = CMTime(seconds: min(sampleCap, (seconds ?? 0) * 0.1), preferredTimescale: 600)
            let cgImage = try? await generator.image(at: time).image
            #if canImport(UIKit)
            let image = cgImage.map { UIImage(cgImage: $0) }
            #else
            let image = cgImage.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            #endif
            return Info(thumbnail: image, durationSeconds: seconds)
        }.value
        infos[url.path] = info
        return info
    }
}

private func mediaDurationSeconds(_ asset: AVURLAsset) async -> Double? {
    guard let duration = try? await asset.load(.duration) else { return nil }
    let seconds = CMTimeGetSeconds(duration)
    return seconds.isFinite && seconds > 0 ? seconds : nil
}

/// 「分:秒」时长文案
public func formattedMediaDuration(_ seconds: Double) -> String {
    let total = max(0, Int(seconds.rounded()))
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: - 图片附件（单图按比例显示，多图方形缩略图换行排列，点按预览）

/// 附件图片缩略图的读取，由各端注入（Mac 读本机或远程缓存，iOS 下载后后台降采样）
@MainActor
public enum AttachmentThumbnails {
    /// 同步读内存缓存（首帧直接出图，滚动复用不闪占位）
    public static var cached: (URL) -> MediaPlatformImage? = { _ in nil }
    /// 异步读取（远程时先下载），按最长边像素降采样
    public static var load: (URL, Int) async -> MediaPlatformImage? = { _, _ in nil }
}

public struct ImageAttachmentGrid: View {
    let items: [MediaReference]
    let alignment: HorizontalAlignment
    let pixelSizes: [String: CGSize]
    let onPreview: (MediaReference) -> Void

    public init(items: [MediaReference], alignment: HorizontalAlignment = .leading, pixelSizes: [String: CGSize] = [:], onPreview: @escaping (MediaReference) -> Void) {
        self.items = items
        self.alignment = alignment
        self.pixelSizes = pixelSizes
        self.onPreview = onPreview
    }

    public var body: some View {
        if items.count == 1, let single = items.first {
            ImageThumbnailCard(item: single, compact: false, pixelSize: pixelSizes[single.url.path]) { onPreview(single) }
        } else {
            FlowLayout(alignment: alignment, spacing: DS.Spacing.sm) {
                ForEach(items) { item in
                    ImageThumbnailCard(item: item, compact: true, pixelSize: pixelSizes[item.url.path]) { onPreview(item) }
                }
            }
        }
    }
}

private struct ImageThumbnailCard: View {
    let item: MediaReference
    let compact: Bool
    let pixelSize: CGSize?
    let onTap: () -> Void

    @State private var image: MediaPlatformImage?
    @State private var isHovering = false
    @Environment(\.fileLocationActions) private var fileLocationActions

    /// 多图缩略图解码的最长边像素
    private static let compactDecodePixels = 360
    /// 单图解码的最长边像素
    private static let singleDecodePixels = 640
    /// 悬停角标底色不透明度
    private static let badgeOpacity: Double = 0.55
    /// 悬停角标内边距
    private static let badgePadding: CGFloat = 6

    private var cornerRadius: CGFloat { compact ? DS.Radius.lg : DS.Radius.xl }

    init(item: MediaReference, compact: Bool, pixelSize: CGSize?, onTap: @escaping () -> Void) {
        self.item = item
        self.compact = compact
        self.pixelSize = pixelSize
        self.onTap = onTap
        _image = State(initialValue: item.url.isFileURL ? AttachmentThumbnails.cached(item.url) : nil)
    }

    private var singleSize: CGSize? {
        guard !compact else { return nil }
        let raw = pixelSize ?? MediaMetadataCache.shared.cachedImageSize(for: item.url)
        return raw.map { ImagePixelSize.fitSize(pixelSize: $0, maxWidth: DS.Layout.attachmentImageMaxWidth, maxHeight: DS.Layout.attachmentImageMaxHeight) }
    }

    var body: some View {
        let singleSize = singleSize
        let thumb = DS.Layout.attachmentThumbSize
        Button(action: onTap) {
            Group {
                if let image {
                    if compact {
                        Image(mediaImage: image).resizable().scaledToFill()
                            .frame(width: thumb, height: thumb)
                            .clipped()
                    } else if let singleSize {
                        Image(mediaImage: image).resizable().scaledToFit()
                            .frame(width: singleSize.width, height: singleSize.height)
                    } else {
                        Image(mediaImage: image).resizable().scaledToFit()
                            .frame(maxWidth: DS.Layout.attachmentImageMaxWidth, maxHeight: DS.Layout.attachmentImageMaxHeight)
                    }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(.fill.tertiary)
                        Image(systemName: "photo").font(.title3).foregroundStyle(.tertiary)
                    }
                    .frame(
                        width: compact ? thumb : (singleSize?.width ?? DS.Layout.attachmentImagePlaceholderWidth),
                        height: compact ? thumb : (singleSize?.height ?? thumb)
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            // scaledToFill 溢出部分虽被裁掉但仍可点，会盖住相邻缩略图：命中区域限定在卡片内
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .hairlineBorder(cornerRadius: cornerRadius, color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder)
            .overlay(alignment: .bottomTrailing) {
                if isHovering {
                    Image(systemName: "arrow.up.forward.square")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(Self.badgePadding)
                        .background(.black.opacity(Self.badgeOpacity), in: Circle())
                        .padding(DS.Spacing.md)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(item.title)
        .contextMenu {
            if let fileLocationActions, item.url.isFileURL {
                Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") { fileLocationActions.open(item.url) }
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") { fileLocationActions.reveal(item.url) }
            }
        }
        .task(id: item.url) {
            if let cached = AttachmentThumbnails.cached(item.url) {
                image = cached
            } else {
                image = await AttachmentThumbnails.load(item.url, compact ? Self.compactDecodePixels : Self.singleDecodePixels)
            }
        }
    }
}

// MARK: - 下载进度环（类 App Store：细底轨 + 进度弧 + 中间停止方块）

struct DownloadProgressRing: View {
    let progress: Double

    /// 环的线宽
    private static let lineWidth: CGFloat = 2.5
    /// 底轨不透明度
    private static let trackOpacity: Double = 0.2
    /// 中间方块边长占环直径的比例
    private static let stopRatio: CGFloat = 0.3
    /// 起步时至少画出的弧长，避免 0% 时看不到进度弧
    private static let minVisibleProgress: Double = 0.03
    /// 停止方块圆角
    private static let stopCornerRadius: CGFloat = 1.5
    /// 进度弧推进动画时长（秒）
    private static let progressAnimationDuration: Double = 0.2

    var body: some View {
        GeometryReader { proxy in
            let side = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle().stroke(.primary.opacity(Self.trackOpacity), lineWidth: Self.lineWidth)
                Circle()
                    .trim(from: 0, to: max(Self.minVisibleProgress, min(progress, 1)))
                    .stroke(style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: Self.progressAnimationDuration), value: progress)
                RoundedRectangle(cornerRadius: Self.stopCornerRadius)
                    .frame(width: side * Self.stopRatio, height: side * Self.stopRatio)
            }
            .frame(width: side, height: side)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement()
        .accessibilityLabel(L("正在下载", "Downloading"))
        .accessibilityValue("\(Int(progress * 100))%")
    }
}

// MARK: - 视频预览卡片（首帧缩略图 + 玻璃播放键 + 时长角标，点按预览）

public struct VideoPreviewCard: View {
    let item: MediaReference
    let onPlay: () -> Void

    @State private var info: VideoInfoCache.Info?
    @State private var isHovering = false
    @Environment(\.fileLocationActions) private var fileLocationActions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 悬停时播放键放大比例
    private static let hoverScale: CGFloat = 1.06
    /// 底部暗角最深处的不透明度，便于辨识文件名与播放键
    private static let vignetteOpacity: Double = 0.45
    /// 时长角标底色不透明度
    private static let badgeOpacity: Double = 0.55

    public init(item: MediaReference, onPlay: @escaping () -> Void) {
        self.item = item
        self.onPlay = onPlay
    }

    public var body: some View {
        let width = DS.Layout.videoCardWidth
        let height = DS.Layout.videoCardHeight
        Button(action: onPlay) {
            ZStack {
                if let thumb = info?.thumbnail {
                    Image(mediaImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: height)
                        .clipped()
                } else {
                    Rectangle().fill(.fill.tertiary)
                }

                LinearGradient(colors: [.clear, .black.opacity(Self.vignetteOpacity)], startPoint: .center, endPoint: .bottom)

                Group {
                    if let progress = RemoteFiles.shared.downloadProgress[item.url.path] {
                        DownloadProgressRing(progress: progress)
                            .foregroundStyle(.white)
                            .padding(DS.Spacing.md)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                    .frame(width: DS.Layout.videoPlayButtonSize, height: DS.Layout.videoPlayButtonSize)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .scaleEffect(isHovering && !reduceMotion ? Self.hoverScale : 1)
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
                            Text(formattedMediaDuration(duration))
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .padding(.horizontal, DS.Spacing.sm)
                                .padding(.vertical, DS.Spacing.xxs)
                                .background(.black.opacity(Self.badgeOpacity), in: Capsule())
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.bottom, DS.Spacing.md)
                }
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous))
            .hairlineBorder(cornerRadius: DS.Radius.xl, color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.controlBorder)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button(L("预览", "Preview"), systemImage: "play.rectangle", action: onPlay)
            if let fileLocationActions, item.url.isFileURL {
                Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") { fileLocationActions.open(item.url) }
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") { fileLocationActions.reveal(item.url) }
            }
        }
        .task(id: item.url) {
            info = VideoInfoCache.shared.cached(item.url)
            if info == nil { info = await VideoInfoCache.shared.load(item.url) }
        }
    }
}

// MARK: - 通用文件卡片（PDF / 文档 / 代码 / 压缩包等，点按预览）

public struct FileAttachmentCard: View {
    let item: MediaReference
    let subtitle: String?
    let onPreview: () -> Void

    @State private var isHovering = false
    @Environment(\.fileLocationActions) private var fileLocationActions

    /// 「在访达中显示」按钮非悬停时的不透明度
    private static let revealIdleOpacity: Double = 0.45

    public init(item: MediaReference, subtitle: String? = nil, onPreview: @escaping () -> Void) {
        self.item = item
        self.subtitle = subtitle
        self.onPreview = onPreview
    }

    private var fallbackSubtitle: String {
        let ext = item.url.pathExtension.uppercased()
        return ext.isEmpty ? L("文件", "File") : ext
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            Button(action: onPreview) {
                HStack(spacing: DS.Spacing.lg) {
                    Group {
                        if let progress = RemoteFiles.shared.downloadProgress[item.url.path] {
                            DownloadProgressRing(progress: progress)
                                .foregroundStyle(.tint)
                        } else {
                            FileTypeIcon(url: item.url)
                        }
                    }
                        .frame(width: DS.Layout.fileIconSize, height: DS.Layout.fileIconSize)
                    VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                        Text(item.title)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(subtitle ?? MediaMetadataCache.shared.cachedFileSubtitle(for: item.url) ?? fallbackSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Spacer(minLength: DS.Spacing.xs)

            if let fileLocationActions, item.url.isFileURL {
                Button {
                    fileLocationActions.reveal(item.url)
                } label: {
                    Image(systemName: "folder")
                        .font(.subheadline)
                        .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .opacity(isHovering ? 1 : Self.revealIdleOpacity)
                .help(L("在访达中显示", "Reveal in Finder"))
            }
        }
        .padding(.horizontal, DS.Spacing.lg)
        .padding(.vertical, DS.Spacing.md)
        .frame(minWidth: DS.Layout.fileCardMinWidth, maxWidth: DS.Layout.mediaCardWidth)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg, color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder)
        .onHover { isHovering = $0 }
        .help(item.url.path)
        .contextMenu {
            Button(L("预览", "Preview"), systemImage: "eye", action: onPreview)
            if let fileLocationActions, item.url.isFileURL {
                Button(L("在默认应用中打开", "Open in Default App"), systemImage: "arrow.up.forward.square") { fileLocationActions.open(item.url) }
                Button(L("在访达中显示", "Reveal in Finder"), systemImage: "folder") { fileLocationActions.reveal(item.url) }
            }
            if item.url.isFileURL {
                Button(L("拷贝路径", "Copy Path"), systemImage: "doc.on.doc") { copyToPasteboard(item.url.path) }
            }
        }
    }
}

/// 文件类型图标：Mac 用系统文件图标，iOS 按类型选 SF Symbol
private struct FileTypeIcon: View {
    let url: URL

    var body: some View {
        #if canImport(AppKit) && !targetEnvironment(macCatalyst)
        Image(nsImage: Self.icon(for: url.path))
            .resizable()
            .scaledToFit()
        #else
        Image(systemName: Self.symbol(for: url))
            .resizable()
            .scaledToFit()
            .fontWeight(.light)
            .foregroundStyle(.secondary)
        #endif
    }

    #if canImport(AppKit) && !targetEnvironment(macCatalyst)
    @MainActor private static var icons: [String: NSImage] = [:]

    @MainActor private static func icon(for path: String) -> NSImage {
        if let hit = icons[path] { return hit }
        let icon = NSWorkspace.shared.icon(forFile: path)
        icons[path] = icon
        return icon
    }
    #endif

    static func symbol(for url: URL) -> String {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return "doc" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .text) { return "doc.plaintext" }
        return "doc"
    }
}
