import LuluBotClient
import LuluBotCore
import SwiftUI
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// 回复里的图片 / 文件附件卡片（Mac 与 iOS 共用；视频、音频等都用文件卡片）：
// 远程文件经 `RemoteFiles` 下载后再读；点卡片预览由各端注入（Mac Quick Look、iOS 下载后系统预览），
// 「在默认应用中打开 / 在访达中显示」只在注入了 `fileLocationActions` 的 Mac 上出现。

#if canImport(UIKit)
public typealias MediaPlatformImage = UIImage
#elseif canImport(AppKit)
public typealias MediaPlatformImage = NSImage
#endif

extension Image {
    init(mediaImage: MediaPlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: mediaImage)
        #else
        self.init(nsImage: mediaImage)
        #endif
    }
}

extension MediaPlatformImage {
    /// 图片的像素尺寸：缺失预测量文件头信息（如 iOS 远程图）时用于计算精确自适应边框尺寸
    var pixelSize: CGSize {
        #if canImport(UIKit)
        CGSize(width: size.width * scale, height: size.height * scale)
        #else
        if let cgImage = cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CGSize(width: cgImage.width, height: cgImage.height)
        }
        return size
        #endif
    }
}

// MARK: - 图片附件（单图按比例显示，多图方形缩略图换行排列，点按预览）

/// 附件与内联图片缩略图读取（双端统一走 PreviewImageCache，按连接 RemoteFiles 隔离缓存）
@MainActor
public enum AttachmentThumbnails {
    /// 同步读内存缓存（纯内存查找，零磁盘 I/O；优先目标分辨率，未就绪时复用同路径已解码档位）
    public static func cached(
        for url: URL,
        maxPixelSize: Int = PreviewImageCache.defaultThumbnailMaxPixelSize,
        remoteFiles: RemoteFiles
    ) -> MediaPlatformImage? {
        guard url.isFileURL, let local = remoteFiles.cached(url.path) else { return nil }
        guard let hit = PreviewImageCache.shared.bestCachedImage(
            for: URL(fileURLWithPath: local),
            preferredMaxPixelSize: maxPixelSize
        ) else { return nil }
        return platformImage(from: hit.image)
    }

    /// 异步下载并按最长边像素后台降采样解码
    public static func load(for url: URL, maxPixelSize: Int, remoteFiles: RemoteFiles) async -> MediaPlatformImage? {
        guard url.isFileURL, let local = await remoteFiles.fetch(url) else { return nil }
        guard let cgImage = await PreviewImageCache.shared.loadImage(
            for: local,
            maxPixelSize: maxPixelSize,
            priority: .utility
        ) else { return nil }
        if MediaMetadataCache.shared.cachedImageSize(for: url) == nil {
            MediaMetadataCache.shared.storeImageSize(
                CGSize(width: cgImage.width, height: cgImage.height),
                forPath: url.path
            )
        }
        return platformImage(from: cgImage)
    }

    private static func platformImage(from cgImage: CGImage) -> MediaPlatformImage {
        #if canImport(UIKit)
        UIImage(cgImage: cgImage)
        #else
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #endif
    }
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

    /// 单图附件卡片的精确渲染尺寸：优先预测量/元数据缓存，缺失时按已加载图片自身像素尺寸等比收敛，避免外框撑满 4:3 留白
    public static func resolvedSingleDisplaySize(
        premeasuredPixelSize: CGSize?,
        cachedPixelSize: CGSize?,
        loadedImagePixelSize: CGSize?,
        maxWidth: CGFloat = DS.Layout.attachmentImageMaxWidth,
        maxHeight: CGFloat = DS.Layout.attachmentImageMaxHeight
    ) -> CGSize? {
        guard let raw = premeasuredPixelSize ?? cachedPixelSize ?? loadedImagePixelSize,
              raw.width > 0, raw.height > 0 else { return nil }
        return ImagePixelSize.fitSize(pixelSize: raw, maxWidth: maxWidth, maxHeight: maxHeight)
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
    @Environment(\.remoteFiles) private var remoteFiles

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
        _image = State(initialValue: nil)
    }

    private var decodePixels: Int {
        compact ? Self.compactDecodePixels : Self.singleDecodePixels
    }

    /// 首帧直接读所属连接的缓存（避免不同服务器同路径图片串图）
    private var cachedThumbnail: MediaPlatformImage? {
        AttachmentThumbnails.cached(for: item.url, maxPixelSize: decodePixels, remoteFiles: remoteFiles)
    }

    private func singleSize(loadedImage: MediaPlatformImage?) -> CGSize? {
        guard !compact else { return nil }
        return ImageAttachmentGrid.resolvedSingleDisplaySize(
            premeasuredPixelSize: pixelSize,
            cachedPixelSize: MediaMetadataCache.shared.cachedImageSize(for: item.url),
            loadedImagePixelSize: loadedImage?.pixelSize
        )
    }

    var body: some View {
        let thumb = DS.Layout.attachmentThumbSize
        let displayedImage = image ?? cachedThumbnail
        let singleSize = singleSize(loadedImage: displayedImage)
        Button(action: onTap) {
            Group {
                if let displayedImage {
                    if compact {
                        Image(mediaImage: displayedImage).resizable().scaledToFill()
                            .frame(width: thumb, height: thumb)
                            .clipped()
                    } else if let singleSize {
                        Image(mediaImage: displayedImage).resizable().scaledToFit()
                            .frame(width: singleSize.width, height: singleSize.height)
                    } else {
                        Image(mediaImage: displayedImage).resizable().scaledToFit()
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
        .nativeContextActions(cornerRadius: cornerRadius) {
            guard let fileLocationActions, item.url.isFileURL else { return MenuModel(elements: []) }
            return MenuModel(elements: [
                .action(title: L("在默认应用中打开", "Open in Default App"), icon: .systemImage("arrow.up.forward.square")) {
                    fileLocationActions.open(item.url)
                },
                .action(title: L("在访达中显示", "Reveal in Finder"), icon: .systemImage("folder")) {
                    fileLocationActions.reveal(item.url)
                }
            ])
        }
        .task(id: item.url) {
            if let cachedImage = cachedThumbnail {
                image = cachedImage
            } else {
                image = await AttachmentThumbnails.load(for: item.url, maxPixelSize: decodePixels, remoteFiles: remoteFiles)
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

// MARK: - 回复文件卡片单行横向列表（Mac 与 iOS 共用）

/// 双端共享的文件卡片展示模型与右键/长按菜单构建（Mac SwiftUI 与 iOS UIKit 共用同一份逻辑）
struct FileAttachmentCardModel: Equatable {
    let item: MediaReference
    let title: String
    let subtitle: String
    let symbolName: String
    let downloadProgress: Double?
    let showsDownloadedIcon: Bool

    @MainActor
    static func resolve(
        item: MediaReference,
        subtitle: String?,
        hasFileLocationActions: Bool,
        remoteFiles: RemoteFiles
    ) -> FileAttachmentCardModel {
        let path = item.url.path
        let progress = remoteFiles.downloadProgress[path]
        let ext = item.url.pathExtension
        let resolvedSubtitle: String
        if let bytes = remoteFiles.cachedFileSize(for: path) {
            // 远程文件拿到真实大小后统一显示「类型 · 大小」，覆盖只有扩展名的旧副标题
            resolvedSubtitle = Self.formattedSubtitle(ext: ext, sizeBytes: bytes, language: L10n.resolved)
        } else {
            resolvedSubtitle = subtitle
                ?? MediaMetadataCache.shared.cachedFileSubtitle(for: item.url)
                ?? Self.formattedSubtitle(ext: ext, sizeBytes: nil, language: L10n.resolved)
        }
        let showsDownloaded = !hasFileLocationActions
            && item.url.isFileURL
            && progress == nil
            && remoteFiles.isDownloaded(path)
        return FileAttachmentCardModel(
            item: item,
            title: item.title,
            subtitle: resolvedSubtitle,
            symbolName: FileTypeIcon.symbol(for: item.url),
            downloadProgress: progress,
            showsDownloadedIcon: showsDownloaded
        )
    }

    /// 文件卡片副标题统一格式：`扩展名 · 大小`（无扩展名回退「文件」，大小未知只显示类型），Mac 与 iOS 共用
    nonisolated static func formattedSubtitle(ext: String, sizeBytes: Int64?, language: ResolvedLanguage) -> String {
        let normalizedExt = ext.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let label = normalizedExt.isEmpty ? (language == .zhHans ? "文件" : "File") : normalizedExt
        guard let sizeBytes else { return label }
        let sizeText = ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        return "\(label) · \(sizeText)"
    }

    @MainActor
    func menuModel(
        fileLocationActions: FileLocationActions? = nil,
        remoteFiles: RemoteFiles,
        onPreview: @escaping @MainActor () -> Void
    ) -> MenuModel {
        var elements: [MenuElement] = [
            .action(title: L("预览", "Preview"), icon: .systemImage("eye")) {
                onPreview()
            }
        ]
        if let fileLocationActions, item.url.isFileURL {
            elements.append(.action(title: L("在默认应用中打开", "Open in Default App"), icon: .systemImage("arrow.up.forward.square")) {
                fileLocationActions.open(item.url)
            })
            elements.append(.action(title: L("在访达中显示", "Reveal in Finder"), icon: .systemImage("folder")) {
                fileLocationActions.reveal(item.url)
            })
        }
        if item.url.isFileURL {
            elements.append(.action(title: L("拷贝路径", "Copy Path"), icon: .systemImage("doc.on.doc")) {
                copyToPasteboard(item.url.path)
            })
        }
        if item.url.isFileURL, remoteFiles.canRemoveDownload(item.url.path) {
            elements.append(.separator)
            elements.append(.action(title: L("移除下载", "Remove Download"), icon: .systemImage("trash"), role: .destructive) {
                remoteFiles.removeDownload(item.url.path)
            })
        }
        return MenuModel(elements: elements)
    }
}

/// 回复下方的文件卡片列表：所有文件单行展示并支持横向滚动，不折叠
public struct FileAttachmentList: View {
    let items: [MediaReference]
    let subtitles: [String: String]
    /// 左右延伸边距（iOS 传入对话流水平边距，使卡片滑出时贴屏幕边缘自然裁切）
    let edgeBleed: CGFloat
    let onPreview: (MediaReference) -> Void
    @Environment(\.remoteFiles) private var remoteFiles

    public init(
        items: [MediaReference],
        subtitles: [String: String] = [:],
        edgeBleed: CGFloat = 0,
        onPreview: @escaping (MediaReference) -> Void
    ) {
        self.items = items
        self.subtitles = subtitles
        self.edgeBleed = edgeBleed
        self.onPreview = onPreview
    }

    public var body: some View {
        #if canImport(UIKit)
        UIKitFileAttachmentListRepresentable(
            entries: items.map { item in
                FileAttachmentCardModel.resolve(
                    item: item,
                    subtitle: subtitles[item.url.path],
                    hasFileLocationActions: false,
                    remoteFiles: remoteFiles
                )
            },
            remoteFiles: remoteFiles,
            edgeBleed: edgeBleed,
            onPreview: onPreview
        )
        .padding(.horizontal, -edgeBleed)
        .task(id: items.map(\.url)) {
            for item in items {
                remoteFiles.checkDownloaded(item.url.path)
                await remoteFiles.probeSize(item.url.path)
            }
        }
        #else
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Spacing.md) {
                ForEach(items) { item in
                    FileAttachmentCard(item: item, subtitle: subtitles[item.url.path]) {
                        onPreview(item)
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .contentMargins(.horizontal, edgeBleed, for: .scrollContent)
        .padding(.horizontal, -edgeBleed)
        #endif
    }
}

// MARK: - 通用文件卡片（视频 / 音频 / PDF / 文档 / 代码 / 压缩包等，点按预览）

public struct FileAttachmentCard: View {
    let item: MediaReference
    let subtitle: String?
    let onPreview: () -> Void

    @State private var isHovering = false
    @Environment(\.fileLocationActions) private var fileLocationActions
    @Environment(\.remoteFiles) private var remoteFiles

    /// 「在访达中显示」按钮非悬停时的不透明度
    private static let revealIdleOpacity: Double = 0.45

    public init(item: MediaReference, subtitle: String? = nil, onPreview: @escaping () -> Void) {
        self.item = item
        self.subtitle = subtitle
        self.onPreview = onPreview
    }

    public var body: some View {
        let model = FileAttachmentCardModel.resolve(
            item: item,
            subtitle: subtitle,
            hasFileLocationActions: fileLocationActions != nil,
            remoteFiles: remoteFiles
        )
        HStack(spacing: DS.Spacing.xs) {
            Button(action: onPreview) {
                HStack(spacing: DS.Spacing.xs) {
                    HStack(spacing: DS.Spacing.lg) {
                        Group {
                            if let progress = model.downloadProgress {
                                DownloadProgressRing(progress: progress)
                                    .foregroundStyle(Color.secondary)
                                    .frame(width: DS.Layout.fileDownloadRingSize, height: DS.Layout.fileDownloadRingSize)
                            } else {
                                FileTypeIcon(url: item.url)
                            }
                        }
                        .frame(width: DS.Layout.fileIconSize, height: DS.Layout.fileIconSize)
                        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                            Text(model.title)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(model.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if model.showsDownloadedIcon {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.green)
                            .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                            .accessibilityLabel(L("已下载", "Downloaded"))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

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
        .frame(width: DS.Layout.fileCardWidth, alignment: .leading)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        .hairlineBorder(cornerRadius: DS.Radius.lg, color: isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder)
        .onHover { isHovering = $0 }
        .task(id: item.url) { remoteFiles.checkDownloaded(item.url.path) }
        .help(item.url.path)
        .nativeContextActions(cornerRadius: DS.Radius.lg) {
            model.menuModel(fileLocationActions: fileLocationActions, remoteFiles: remoteFiles) {
                onPreview()
            }
        }
    }
}

/// 文件类型图标：Mac 用系统文件图标，iOS 按类型选 SF Symbol
struct FileTypeIcon: View {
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
        if type.conforms(to: .movie) { return "film" }
        if type.conforms(to: .audio) { return "music.note" }
        if type.conforms(to: .pdf) { return "doc.richtext" }
        if type.conforms(to: .archive) { return "doc.zipper" }
        if type.conforms(to: .spreadsheet) { return "tablecells" }
        if type.conforms(to: .presentation) { return "rectangle.on.rectangle" }
        if type.conforms(to: .sourceCode) || type.conforms(to: .text) { return "doc.plaintext" }
        return "doc"
    }
}

/// 回复附件里的网页链接胶囊列表（Mac 与 iOS 共用）：点击交由系统打开
public struct URLAttachmentList: View {
    public let items: [MediaReference]
    public let alignment: HorizontalAlignment

    @Environment(\.openURL) private var openURL

    public init(items: [MediaReference], alignment: HorizontalAlignment = .leading) {
        self.items = items
        self.alignment = alignment
    }

    public var body: some View {
        VStack(alignment: alignment, spacing: DS.Spacing.sm) {
            ForEach(items) { item in
                Button {
                    openURL(item.url)
                } label: {
                    Label(item.title, systemImage: "link")
                        .font(.subheadline)
                        .lineLimit(1)
                        .padding(.horizontal, DS.Spacing.xl)
                        .padding(.vertical, DS.Spacing.md)
                        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        .hairlineBorder(cornerRadius: DS.Radius.lg, color: DS.Stroke.subtleBorder)
                }
                .buttonStyle(.plain)
                #if os(macOS)
                .pointerStyle(.link)
                .help(item.url.absoluteString)
                #endif
            }
        }
    }
}
