import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 生成内容卡片条目（跨服务器汇总后的单条内容）
struct GeneratedContentEntry: Identifiable {
    let id: String
    let serverId: String
    let serverName: String
    let connection: ServerConnection<ConversationModels>
    let meta: GeneratedContentMeta
}

/// 生成内容在界面上的呈现方式：按 kind 分派，已知三类各有封面样式，未知类型走通用文件卡，便于后续扩展
enum GeneratedContentPresentation: Equatable {
    case web
    case image
    case video
    case file(kind: String)

    init(kind: String) {
        switch kind {
        case GeneratedContentKind.web: self = .web
        case GeneratedContentKind.image: self = .image
        case GeneratedContentKind.video: self = .video
        default: self = .file(kind: kind)
        }
    }

    var kindLabel: String {
        switch self {
        case .web: return L("网页", "Web")
        case .image: return L("图片", "Image")
        case .video: return L("视频", "Video")
        case .file(let kind):
            let trimmed = kind.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? L("生成内容", "Content") : trimmed
        }
    }

    var symbolName: String {
        switch self {
        case .web: return "safari"
        case .image: return "photo"
        case .video: return "video"
        case .file: return "doc"
        }
    }
}

/// 生成内容卡片：正方形圆角封面 + 标题（最多 2 行）+ 时间副标题
struct GeneratedContentCard: View {
    let entry: GeneratedContentEntry
    let showsServerName: Bool
    let showsBotName: Bool

    private var meta: GeneratedContentMeta { entry.meta }
    private var presentation: GeneratedContentPresentation { GeneratedContentPresentation(kind: meta.kind) }

    var body: some View {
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
                badge("v\(meta.currentVersion)", background: Color(.systemBackground).opacity(0.88), foreground: .primary)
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
            Color(.secondarySystemBackground)
            Image(systemName: symbol)
                .font(.largeTitle)
                .foregroundStyle(.tertiary)
        }
        .overlay(alignment: .topLeading) {
            badge(label, background: Color(.systemBackground).opacity(0.88), foreground: .secondary)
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

/// 加载中的 2 列骨架卡片
struct GeneratedContentSkeletonCard: View {
    var body: some View {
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
