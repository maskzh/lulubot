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

// 回复里的视频 / 音频 / 文件附件卡片（Mac 与 iOS 共用）：
// 远程文件经 `RemoteFiles` 下载后再读；点卡片预览由各端注入（Mac Quick Look、iOS 下载后系统预览），
// 「在默认应用中打开 / 在访达中显示」只在注入了 `fileLocationActions` 的 Mac 上出现。

#if canImport(UIKit)
private typealias MediaPlatformImage = UIImage
#elseif canImport(AppKit)
private typealias MediaPlatformImage = NSImage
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

                Image(systemName: "play.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white)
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

// MARK: - 音频内联播放卡片（远程文件首次播放时下载）

public struct AudioPlayerCard: View {
    let item: MediaReference

    @State private var player: AVPlayer?
    @State private var isPlaying = false
    @State private var isLoading = false
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isHovering = false
    @State private var timeObserver: Any?
    @Environment(\.fileLocationActions) private var fileLocationActions

    /// 播放进度刷新间隔（秒）
    private static let progressInterval: Double = 0.2
    /// 距结尾小于该值（秒）视为播放完毕，回到开头
    private static let endTolerance: Double = 0.15
    /// 进度条底轨不透明度
    private static let trackOpacity: Double = 0.12

    public init(item: MediaReference) {
        self.item = item
    }

    public var body: some View {
        HStack(spacing: DS.Spacing.lg) {
            Button(action: togglePlayback) {
                Group {
                    if isLoading {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.callout.weight(.semibold))
                    }
                }
                .foregroundStyle(.white)
                .frame(width: DS.Layout.audioPlayButtonSize, height: DS.Layout.audioPlayButtonSize)
                .background(Color.orange.gradient, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPlaying ? L("暂停", "Pause") : L("播放", "Play"))

            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                Text(item.title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)

                GeometryReader { proxy in
                    let ratio = duration > 0 ? min(max(currentTime / duration, 0), 1) : 0
                    ZStack(alignment: .leading) {
                        Capsule().fill(.primary.opacity(Self.trackOpacity))
                        Capsule().fill(Color.orange).frame(width: max(0, proxy.size.width * ratio))
                    }
                }
                .frame(height: DS.Layout.audioProgressHeight)

                HStack {
                    Text(formattedMediaDuration(currentTime))
                    Spacer()
                    if duration > 0 {
                        Text(formattedMediaDuration(duration))
                    }
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            if isHovering, let fileLocationActions, item.url.isFileURL {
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
                .help(L("在访达中显示", "Reveal in Finder"))
            }
        }
        .padding(.horizontal, DS.Spacing.xl)
        .padding(.vertical, DS.Spacing.md)
        .frame(width: DS.Layout.mediaCardWidth)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg)
        .onHover { isHovering = $0 }
        .task(id: item.url) {
            // 只读已在本机的文件取时长；远程文件等首次播放下载后再取
            guard let local = RemoteFiles.shared.cached(item.url.path) else { return }
            if let seconds = await mediaDurationSeconds(AVURLAsset(url: URL(fileURLWithPath: local))) { duration = seconds }
        }
        .onDisappear { tearDownPlayer() }
    }

    private func togglePlayback() {
        if isPlaying {
            player?.pause()
            isPlaying = false
            return
        }
        if let player {
            player.play()
            isPlaying = true
            return
        }
        guard !isLoading else { return }
        isLoading = true
        Task { @MainActor in
            defer { isLoading = false }
            guard let local = await RemoteFiles.shared.fetch(item.url) else { return }
            if duration == 0, let seconds = await mediaDurationSeconds(AVURLAsset(url: local)) { duration = seconds }
            #if os(iOS)
            // 静音开关打开时也能播放
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            #endif
            let newPlayer = AVPlayer(url: local)
            let total = duration
            let endTolerance = Self.endTolerance
            timeObserver = newPlayer.addPeriodicTimeObserver(
                forInterval: CMTime(seconds: Self.progressInterval, preferredTimescale: 600),
                queue: .main
            ) { time in
                let seconds = CMTimeGetSeconds(time)
                MainActor.assumeIsolated {
                    if seconds.isFinite { currentTime = seconds }
                    if total > 0, seconds >= total - endTolerance {
                        isPlaying = false
                        currentTime = 0
                        newPlayer.pause()
                        newPlayer.seek(to: .zero)
                    }
                }
            }
            player = newPlayer
            newPlayer.play()
            isPlaying = true
        }
    }

    private func tearDownPlayer() {
        player?.pause()
        if let timeObserver {
            player?.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player = nil
        isPlaying = false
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
                    FileTypeIcon(url: item.url)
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
