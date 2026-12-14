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

private extension Image {
    init(mediaImage: MediaPlatformImage) {
        #if canImport(UIKit)
        self.init(uiImage: mediaImage)
        #else
        self.init(nsImage: mediaImage)
        #endif
    }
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
        .nativeContextActions {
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

// MARK: - 回复文件卡片折叠列表（Mac 与 iOS 共用；超过 2 个默认折叠）

/// 回复下方文件卡片的折叠策略：超过 2 个时默认只展示前 2 个，其余折叠在展开按钮后
public enum FileAttachmentCollapse {
    /// 折叠态默认展示的文件卡片数量上限
    public static let defaultVisibleCount = 2

    /// 是否需要折叠
    public static func isCollapsible(count: Int) -> Bool {
        count > defaultVisibleCount
    }

    /// 按展开状态返回当前应展示的文件切片
    public static func visibleItems(_ items: [MediaReference], isExpanded: Bool) -> [MediaReference] {
        guard !isExpanded, isCollapsible(count: items.count) else { return items }
        return Array(items.prefix(defaultVisibleCount))
    }

    /// 折叠时隐藏的文件数量
    public static func hiddenCount(total: Int) -> Int {
        max(0, total - defaultVisibleCount)
    }

    /// 展开 / 收起按钮文案
    public static func toggleTitle(total: Int, isExpanded: Bool, language: ResolvedLanguage? = nil) -> String {
        let pick: (String, String) -> String = { zh, en in
            if let language { return language == .en ? en : zh }
            return L(zh, en)
        }
        if isExpanded {
            return pick("收起", "Show less")
        }
        let hidden = hiddenCount(total: total)
        return pick(
            "展开其余 \(hidden) 个文件",
            hidden == 1 ? "Show 1 more file" : "Show \(hidden) more files"
        )
    }
}

/// 回复下方的文件卡片列表：Mac 横向换行排布、iOS 纵向排布，超过 2 个时两端统一折叠
public struct FileAttachmentList: View {
    let items: [MediaReference]
    let alignment: HorizontalAlignment
    let subtitles: [String: String]
    let isExpanded: Bool
    let onToggleExpanded: () -> Void
    let onPreview: (MediaReference) -> Void

    public init(
        items: [MediaReference],
        alignment: HorizontalAlignment = .leading,
        subtitles: [String: String] = [:],
        isExpanded: Bool = false,
        onToggleExpanded: @escaping () -> Void = {},
        onPreview: @escaping (MediaReference) -> Void
    ) {
        self.items = items
        self.alignment = alignment
        self.subtitles = subtitles
        self.isExpanded = isExpanded
        self.onToggleExpanded = onToggleExpanded
        self.onPreview = onPreview
    }

    public var body: some View {
        let visibleItems = FileAttachmentCollapse.visibleItems(items, isExpanded: isExpanded)
        VStack(alignment: alignment, spacing: DS.Spacing.md) {
            #if os(macOS)
            FlowLayout(alignment: alignment, spacing: DS.Spacing.md) {
                ForEach(visibleItems) { item in
                    FileAttachmentCard(item: item, subtitle: subtitles[item.url.path]) {
                        onPreview(item)
                    }
                }
            }
            #else
            VStack(alignment: alignment, spacing: DS.Spacing.md) {
                ForEach(visibleItems) { item in
                    FileAttachmentCard(item: item, subtitle: subtitles[item.url.path]) {
                        onPreview(item)
                    }
                }
            }
            #endif

            if FileAttachmentCollapse.isCollapsible(count: items.count) {
                Button(action: onToggleExpanded) {
                    HStack(spacing: DS.Spacing.xs) {
                        Text(FileAttachmentCollapse.toggleTitle(total: items.count, isExpanded: isExpanded))
                            .font(.subheadline.weight(.medium))
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .padding(.vertical, DS.Spacing.xxs)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverTextButton()
            }
        }
    }
}

// MARK: - 通用文件卡片（视频 / 音频 / PDF / 文档 / 代码 / 压缩包等，点按预览）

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
                                .foregroundStyle(Color.secondary)
                                .frame(width: DS.Layout.fileDownloadRingSize, height: DS.Layout.fileDownloadRingSize)
                        } else {
                            FileTypeIcon(url: item.url)
                                .overlay(alignment: .bottomTrailing) {
                                    if RemoteFiles.shared.isDownloaded(item.url.path) {
                                        Image(systemName: "checkmark.circle.fill")
                                            .resizable()
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, Color.green)
                                            .frame(width: DS.Layout.fileDownloadedBadgeSize, height: DS.Layout.fileDownloadedBadgeSize)
                                            .accessibilityLabel(L("已下载", "Downloaded"))
                                    }
                                }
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
        .task(id: item.url) { RemoteFiles.shared.checkDownloaded(item.url.path) }
        .help(item.url.path)
        .nativeContextActions {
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
            if item.url.isFileURL, RemoteFiles.shared.canRemoveDownload(item.url.path) {
                elements.append(.separator)
                elements.append(.action(title: L("移除下载", "Remove Download"), icon: .systemImage("trash"), role: .destructive) {
                    RemoteFiles.shared.removeDownload(item.url.path)
                })
            }
            return MenuModel(elements: elements)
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
