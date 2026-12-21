import LuluBotClient
import LuluBotCore
import SwiftUI

/// 生成内容卡片（Mac 与 iOS 共用）：正方形圆角封面 + 标题（最多 2 行）+ 时间副标题
public struct GeneratedContentCard: View {
    public let entry: GeneratedContentEntry
    public let showsServerName: Bool
    public let showsBotName: Bool

    public init(entry: GeneratedContentEntry, showsServerName: Bool, showsBotName: Bool) {
        self.entry = entry
        self.showsServerName = showsServerName
        self.showsBotName = showsBotName
    }

    private var meta: GeneratedContentMeta { entry.meta }
    private var presentation: GeneratedContentPresentation { GeneratedContentPresentation(kind: meta.kind) }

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
            GeneratedContentTimeFormat.shortStamp(meta.updatedAt),
            showsBotName ? meta.botName?.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            showsServerName ? entry.serverName : nil,
        ].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var cover: some View {
        switch presentation {
        case .web:
            webCover
        case .image:
            imageCover
        case .video:
            videoCover
        case .file:
            fileCover
        }
    }

    // MARK: - 三类已知内容封面

    /// 网页封面：品牌色占位图形 + 标题首字 + 「网页」角标（不做真实网页截图）
    private var webCover: some View {
        ZStack {
            LinearGradient(
                colors: [BrandTheme.accent.opacity(0.24), BrandTheme.accent.opacity(0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            Text(firstCharacter)
                .font(.largeTitle.weight(.bold))
                .foregroundStyle(BrandTheme.accent.opacity(0.85))
                .minimumScaleFactor(0.5)
                .padding(DS.Spacing.xxl)
        }
        .overlay(alignment: .topLeading) {
            badge(presentation.kindLabel, background: BrandTheme.accent, foreground: BrandTheme.onAccent)
        }
        .overlay(alignment: .topTrailing) {
            if meta.versions.count > 1 {
                badge("v\(meta.currentVersion)", background: DS.Surface.contentBadgeFill, foreground: .primary)
            }
        }
    }

    /// 图片封面：按需加载内容图片，未加载/失败显示占位
    @ViewBuilder
    private var imageCover: some View {
        if let url = imageURL {
            GeneratedContentImageCover(remoteURL: url)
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
                Text(Self.durationText(durationMs))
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
            DS.Surface.contentCoverFill
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
        }
        .overlay(alignment: .topLeading) {
            badge(label, background: DS.Surface.contentBadgeFill, foreground: .secondary)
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

    private var firstCharacter: String {
        let trimmed = meta.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.first.map(String.init) ?? "网"
    }

    private var imageURL: URL? {
        guard let ref = meta.fileReference() else { return nil }
        return entry.connection.session.resolveGeneratedContentHTTPURL(for: ref)
    }

    private static func durationText(_ durationMs: Int) -> String {
        let totalSeconds = max(0, durationMs / 1000)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

/// 加载中的骨架卡片
public struct GeneratedContentSkeletonCard: View {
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

/// 生成内容图片封面：按需下载可见卡片图片并后台降采样解码，加载中/失败显示占位而非坏图
public struct GeneratedContentImageCover: View {
    /// 封面降采样最大长边像素
    private static let maxPixelSize = 600

    public let remoteURL: URL

    public init(remoteURL: URL) {
        self.remoteURL = remoteURL
    }

    @State private var image: CGImage?
    @State private var didFail = false

    public var body: some View {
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DS.Surface.contentCoverFill)
        .clipped()
        .task(id: remoteURL) {
            await load()
        }
    }

    private func load() async {
        didFail = false
        image = nil
        guard let localURL = await GeneratedContentMediaCache.localURL(for: remoteURL) else {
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
