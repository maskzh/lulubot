import LuluBotCore
import SwiftUI

/// 梅花鹿斑点装饰：围绕中心主体（头像、图标）的一圈淡焦糖光晕，两侧散落大小深浅不一的斑点，
/// 呼应鹿鹿额头的斑点。只作点缀，不参与交互；区域为正方形，主体居中
public struct FawnSpots: View {
    /// 斑点：相对区域中心的偏移、直径（占区域边长）与不透明度；
    /// 手工排布成左右不对称、大小深浅不一的散落感，避开中间图标（|dx| ≥ 0.27）与下方标题（dy ≤ 0.1）
    private static let spots: [(dx: CGFloat, dy: CGFloat, d: CGFloat, opacity: Double)] = [
        (-0.36, -0.16, 0.068, 0.32), (-0.43, -0.02, 0.04, 0.2), (-0.3, 0.05, 0.032, 0.38),
        (-0.27, -0.27, 0.026, 0.16), (-0.46, -0.21, 0.022, 0.12),
        (0.34, -0.2, 0.058, 0.26), (0.41, -0.06, 0.036, 0.36), (0.3, 0.04, 0.045, 0.18),
        (0.28, -0.31, 0.022, 0.3), (0.46, 0.06, 0.024, 0.14),
    ]
    /// 光晕直径（占区域边长）与中心不透明度
    private static let haloDiameter: CGFloat = 0.62
    private static let haloOpacity: Double = 0.16

    public init() {}

    public var body: some View {
        Canvas { context, size in
            let side = min(size.width, size.height)
            let center = CGPoint(x: size.width / 2, y: size.height / 2)

            let haloRadius = side * Self.haloDiameter / 2
            context.fill(
                Path(ellipseIn: CGRect(x: center.x - haloRadius, y: center.y - haloRadius, width: haloRadius * 2, height: haloRadius * 2)),
                with: .radialGradient(
                    Gradient(colors: [BrandTheme.accent.opacity(Self.haloOpacity), BrandTheme.accent.opacity(0)]),
                    center: center, startRadius: 0, endRadius: haloRadius
                )
            )

            for spot in Self.spots {
                let d = spot.d * side
                let x = center.x + spot.dx * side
                let y = center.y + spot.dy * side
                context.fill(
                    Path(ellipseIn: CGRect(x: x - d / 2, y: y - d / 2, width: d, height: d)),
                    with: .color(BrandTheme.accent.opacity(spot.opacity))
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// 空对话页（Mac 与 iOS 共用）：居中头像、鹿斑装饰、Bot 名称与简介 / 开场提示
public struct TranscriptEmptyState: View {
    public let bot: Bot

    /// 空对话页头像直径
    private static let avatarSize: CGFloat = DS.Avatar.empty
    /// 斑点装饰区域相对头像的倍数
    private static let spotsScale: CGFloat = 3

    public init(bot: Bot) {
        self.bot = bot
    }

    /// 优先展示 Bot 非空简介，否则回退为默认开场提示
    public static func descriptionText(for bot: Bot) -> String {
        if let summary = bot.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
            return summary
        }
        return L("输入消息开始对话，按 @ 可调用工具与上下文", "Type a message to start chatting. Press @ for tools and context.")
    }

    public var body: some View {
        ContentUnavailableView {
            VStack(spacing: DS.Spacing.lg) {
                BotAvatar(bot: bot, size: Self.avatarSize)
                    .background {
                        FawnSpots()
                            .frame(width: Self.avatarSize * Self.spotsScale, height: Self.avatarSize * Self.spotsScale)
                    }
                Text(bot.name)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        } description: {
            Text(Self.descriptionText(for: bot))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
