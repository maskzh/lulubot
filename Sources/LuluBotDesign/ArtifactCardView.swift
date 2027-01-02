import LuluBotClient
import LuluBotCore
import SwiftUI

/// 对话流中的原生 Artifact 作品卡片组（Mac 与 iOS 共用）：点击整张卡片即在应用内预览窗 / Sheet 中打开
public struct ArtifactCardStack: View {
    public let items: [ArtifactLink]

    public init(items: [ArtifactLink]) {
        self.items = items
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            ForEach(items) { item in
                ArtifactLinkCard(item: item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 单张 Artifact 卡片：左侧品牌浅底图标、标题与 ID/版本副标题、右侧打开箭头
private struct ArtifactLinkCard: View {
    let item: ArtifactLink

    @State private var isHovering = false
    @Environment(\.openURL) private var openURL

    private var presentation: ArtifactPresentation {
        ArtifactPresentation(kind: item.kind ?? "")
    }

    private var subtitle: String {
        var parts = [presentation.kindLabel, item.reference.id]
        let version = item.reference.version ?? item.currentVersion
        if presentation == .video, let durationMs = item.durationMs, durationMs > 0 {
            parts.append(ArtifactTimeFormat.durationText(durationMs))
        } else if let version {
            parts.append("v\(version)")
        }
        return parts.joined(separator: " · ")
    }

    /// 左侧视觉：与其他类型同尺寸的中性图标块（视频为播放图标，时长只在副标题显示一次）；底色比卡片底深一档（半透明梯度），不用不透明封面色
    @ViewBuilder
    private var leadingVisual: some View {
        if presentation == .video {
            ZStack {
                Rectangle().fill(DS.Surface.infoBadgeFill)
                Image(systemName: "play.fill")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .frame(width: DS.Control.capsuleHeight, height: DS.Control.capsuleHeight)
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        } else {
            Image(systemName: presentation.symbolName)
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: DS.Control.capsuleHeight, height: DS.Control.capsuleHeight)
                .background(DS.Surface.infoBadgeFill, in: RoundedRectangle(cornerRadius: DS.Radius.md, style: .continuous))
        }
    }

    var body: some View {
        Button {
            if let url = URL(string: item.reference.canonicalURLString) {
                openURL(url)
            }
        } label: {
            HStack(spacing: DS.Spacing.lg) {
                leadingVisual

                VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                    Text(item.title)
                        .font(DS.Typography.compactTitle)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle)
                        .font(DS.Typography.compactMeta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: DS.Spacing.md)

                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isHovering ? .primary : .secondary)
                    .padding(DS.Spacing.sm)
                    .background(DS.Surface.infoBadgeFill, in: Circle())
            }
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, DS.Spacing.md)
            .frame(maxWidth: DS.Layout.artifactCardMaxWidth, alignment: .leading)
            .background(DS.Surface.blockFill, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                    .strokeBorder(isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder, lineWidth: DS.Stroke.hairline)
            }
            .contentShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(DS.Motion.hover) { isHovering = hovering }
        }
        .accessibilityLabel(L("打开\(presentation.kindLabel)：\(item.title)", "Open \(presentation.kindLabel): \(item.title)"))
        .help(L("打开 \(item.title)", "Open \(item.title)"))
    }
}
