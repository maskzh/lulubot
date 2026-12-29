import LuluBotClient
import LuluBotCore
import SwiftUI

/// 制品卡片（Mac 与 iOS 共用）：正方形圆角封面 + 标题（最多 2 行）+ 时间副标题
public struct ArtifactCard: View {
    public let entry: ArtifactEntry<ConversationModels>
    public let showsServerName: Bool
    public let showsBotName: Bool

    public init(entry: ArtifactEntry<ConversationModels>, showsServerName: Bool, showsBotName: Bool) {
        self.entry = entry
        self.showsServerName = showsServerName
        self.showsBotName = showsBotName
    }

    private var meta: ArtifactMeta { entry.meta }
    private var presentation: ArtifactPresentation { ArtifactPresentation(kind: meta.kind) }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            cover
                .frame(maxWidth: .infinity)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous))
                .hairlineBorder(cornerRadius: DS.Radius.xl)

            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                Text(meta.title.isEmpty ? meta.id : meta.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        let parts: [String] = [
            ArtifactTimeFormat.shortStamp(meta.updatedAt),
            showsBotName ? meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            showsServerName ? entry.serverName : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var cover: some View {
        switch presentation {
        case .web:
            ArtifactWebCover(entry: entry)
        case .image:
            imageCover
        case .video:
            videoCover
        case .file:
            fileCover
        }
    }

    // MARK: - 三类已知内容封面

    /// 图片封面：按需加载内容图片，未加载/失败显示占位
    @ViewBuilder
    private var imageCover: some View {
        if let url = imageURL {
            ArtifactImageCover(remoteURL: url, serverId: entry.serverId)
        } else {
            placeholderCover(symbol: "photo", label: presentation.kindLabel)
        }
    }

    /// 视频封面：品牌色渐变占位 + 中央播放图标 + 右下角时长
    private var videoCover: some View {
        ZStack {
            LinearGradient(
                colors: [BrandTheme.accent, BrandTheme.accent.opacity(0.55)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Image(systemName: "play.circle.fill")
                .font(.largeTitle)
                .foregroundStyle(BrandTheme.onAccent)
                .shadow(radius: DS.Spacing.xs)
        }
        .overlay(alignment: .bottomTrailing) {
            if let durationMs = meta.currentVersionInfo?.durationMs, durationMs > 0 {
                Text(ArtifactTimeFormat.durationText(durationMs))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, DS.Spacing.sm)
                    .padding(.vertical, DS.Spacing.xxs)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(DS.Spacing.md)
            }
        }
    }

    /// 未知类型通用文件卡：类型图标 + 类型/大小角标，不显示成坏卡
    private var fileCover: some View {
        placeholderCover(symbol: presentation.symbolName, label: presentation.kindLabel)
            .overlay(alignment: .bottomTrailing) {
                if let bytes = meta.currentVersionInfo?.totalBytes, bytes > 0 {
                    badge(
                        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file),
                        background: .black.opacity(0.55),
                        foreground: .white
                    )
                }
            }
    }

    private func placeholderCover(symbol: String, label: String) -> some View {
        ZStack {
            DS.Surface.artifactCoverFill
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
        }
        .overlay(alignment: .topLeading) {
            badge(label, background: DS.Surface.artifactBadgeFill, foreground: .secondary)
        }
    }

    private func badge(_ text: String, background: Color, foreground: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(background, in: Capsule())
            .padding(DS.Spacing.md)
    }

    private var imageURL: URL? {
        guard let ref = meta.fileReference() else { return nil }
        return entry.connection.session.resolveArtifactHTTPURL(for: ref)
    }

}

/// 网页制品真实封面：本地磁盘缓存 → 服务端共享封面 → 离屏快照三级路径，首帧同步读内存缓存避免闪烁
public struct ArtifactWebCover: View {
    /// 封面解码最大长边像素（与 ArtifactImageCover 一致）
    private static let maxPixelSize = 600

    public let entry: ArtifactEntry<ConversationModels>

    @State private var image: CGImage?
    @State private var didFail = false

    public init(entry: ArtifactEntry<ConversationModels>) {
        self.entry = entry
    }

    private var meta: ArtifactMeta { entry.meta }
    private var presentation: ArtifactPresentation { ArtifactPresentation(kind: meta.kind) }
    private var version: Int {
        if meta.currentVersion > 0 { return meta.currentVersion }
        return meta.versions.last?.version ?? 1
    }
    private var hasCover: Bool {
        meta.versionInfo(version)?.hasCover ?? false
    }
    private var coverURL: URL? {
        entry.connection.session.resolveArtifactCoverHTTPURL(for: meta, version: version)
    }
    private var localURL: URL? {
        guard let coverURL else { return nil }
        return ArtifactMediaCache.cachedLocalURL(for: coverURL, serverId: entry.serverId)
    }
    private var cachedImage: CGImage? {
        guard let localURL else { return nil }
        return PreviewImageCache.shared.cachedImage(for: localURL, maxPixelSize: Self.maxPixelSize)
    }

    public var body: some View {
        let displayed = image ?? cachedImage
        Color.clear
            .overlay {
                ZStack {
                    if let displayed {
                        Image(decorative: displayed, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else if didFail {
                        Image(systemName: "safari")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.secondary)
                    }
                }
            }
            .background(DS.Surface.artifactCoverFill)
            .clipped()
            .overlay(alignment: .bottomLeading) {
                badge(coverBadgeText)
            }
            .task(id: "\(entry.serverId)|\(meta.id)|\(version)|\(hasCover)") {
                await load()
            }
    }

    private var coverBadgeText: String {
        if meta.versions.count > 1 {
            return "\(presentation.kindLabel) · v\(meta.currentVersion)"
        }
        return presentation.kindLabel
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, DS.Spacing.sm)
            .padding(.vertical, DS.Spacing.xxs)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(DS.Spacing.md)
    }

    private func load() async {
        guard let coverURL, let localURL else {
            didFail = true
            return
        }
        didFail = false
        // 1. 本地磁盘缓存命中：直接解码，绝不重复启动 WKWebView；服务端尚未记录封面时静默回传
        if FileManager.default.fileExists(atPath: localURL.path) {
            let decoded = await PreviewImageCache.shared.loadImage(
                for: localURL,
                maxPixelSize: Self.maxPixelSize,
                priority: .utility
            )
            guard !Task.isCancelled else { return }
            if let decoded {
                image = decoded
                if !hasCover, let data = try? Data(contentsOf: localURL) {
                    entry.connection.session.uploadArtifactCoverIfNeeded(id: meta.id, version: version, data: data)
                }
                return
            }
        }
        // 2. 服务端已有封面：直接下载到同一本地缓存路径并解码（0 次 WKWebView）
        if hasCover,
           let downloaded = await ArtifactMediaCache.localURL(for: coverURL, serverId: entry.serverId) {
            let decoded = await PreviewImageCache.shared.loadImage(
                for: downloaded,
                maxPixelSize: Self.maxPixelSize,
                priority: .utility
            )
            guard !Task.isCancelled else { return }
            if let decoded {
                image = decoded
                return
            }
        }
        // 3. 均未命中：离屏快照一次，写入本地磁盘缓存并后台静默回传服务端
        guard let webURL = entry.connection.session.resolveArtifactHTTPURL(for: meta.webReference(version: version)) else {
            didFail = true
            return
        }
        guard let jpeg = await ArtifactWebCoverSnapshotter.shared.snapshot(
            url: webURL,
            serverId: entry.serverId,
            artifactId: meta.id,
            version: version
        ) else {
            if !Task.isCancelled { didFail = true }
            return
        }
        // 即使视图已滚出屏幕被取消，也先落盘并静默回传，避免刚截好的封面被丢弃后重复截图
        guard let savedURL = try? ArtifactMediaCache.saveLocalData(jpeg, for: coverURL, serverId: entry.serverId) else {
            if !Task.isCancelled { didFail = true }
            return
        }
        entry.connection.session.uploadArtifactCoverIfNeeded(id: meta.id, version: version, data: jpeg)
        guard !Task.isCancelled else { return }
        let decoded = await PreviewImageCache.shared.loadImage(
            for: savedURL,
            maxPixelSize: Self.maxPixelSize,
            priority: .utility
        )
        guard !Task.isCancelled else { return }
        if let decoded {
            image = decoded
        } else {
            didFail = true
        }
    }
}

/// 加载中的骨架卡片
public struct ArtifactSkeletonCard: View {
    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            RoundedRectangle(cornerRadius: DS.Radius.xl, style: .continuous)
                .fill(.fill.tertiary)
                .aspectRatio(1, contentMode: .fit)
            RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                .fill(.fill.tertiary)
                .frame(height: DS.FontSize.lg)
                .frame(maxWidth: .infinity, alignment: .leading)
            RoundedRectangle(cornerRadius: DS.Radius.xs, style: .continuous)
                .fill(.fill.quaternary)
                .frame(width: DS.Layout.tableCellMinWidth / 2, height: DS.FontSize.xs)
        }
    }
}

/// 制品图片封面：按需下载可见卡片图片并后台降采样解码，加载中/失败显示占位而非坏图
public struct ArtifactImageCover: View {
    /// 封面降采样最大长边像素
    private static let maxPixelSize = 600

    public let remoteURL: URL
    /// 所属服务器的稳定 ID，用于按服务隔离缓存
    public let serverId: String

    public init(remoteURL: URL, serverId: String) {
        self.remoteURL = remoteURL
        self.serverId = serverId
    }

    @State private var image: CGImage?
    @State private var didFail = false

    public var body: some View {
        // 用 Color.clear 承接网格给定的正方形尺寸，overlay 内容严格裁切在格子内，避免 scaledToFill 溢出遮挡相邻卡片
        Color.clear
            .overlay {
                ZStack {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .scaledToFill()
                    } else if didFail {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.secondary)
                    }
                }
            }
            .background(DS.Surface.artifactCoverFill)
            .clipped()
            .task(id: "\(serverId)|\(remoteURL.absoluteString)") {
                await load()
            }
    }

    private func load() async {
        didFail = false
        image = nil
        guard let localURL = await ArtifactMediaCache.localURL(for: remoteURL, serverId: serverId) else {
            didFail = true
            return
        }
        guard !Task.isCancelled else { return }
        let decoded = await PreviewImageCache.shared.loadImage(
            for: localURL,
            maxPixelSize: Self.maxPixelSize,
            priority: .utility
        )
        if Task.isCancelled { return }
        if let decoded {
            image = decoded
        } else {
            didFail = true
        }
    }
}
