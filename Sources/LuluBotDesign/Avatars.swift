import LuluBotCore
import SwiftUI

/// 鹿鹿角色头像（图形定义见 FawnFacePainter）：与其他 Bot 同尺寸的浅品牌色圆底，脖子底边落在圆底下沿，
/// 下半身按圆裁切，上半身（鹿角、耳朵、吻部）不裁，鹿角略伸出圆的上沿
public struct LuluAvatar: View {
    let size: CGFloat
    /// true：鹿角伸出圆形；false：整个角色缩进头像位（玻璃控件内、渲染成位图时用，伸出的部分会被盖住或裁掉）
    var overflows = true

    public init(size: CGFloat, overflows: Bool = true) {
        self.size = size
        self.overflows = overflows
    }

    /// 圆底直径折合的网格格数：鹿鹿 28 行比圆底略高，鹿角伸出上沿约 2%
    private static let circleCells: CGFloat = 27.5

    public var body: some View {
        if overflows {
            badge
        } else {
            fitted
        }
    }

    private var badge: some View {
        let cell = size / Self.circleCells
        let rise = Self.rise(for: size)
        let circle = CGRect(x: 0, y: rise, width: size, height: size)
        return ZStack(alignment: .top) {
            Circle()
                .fill(BrandTheme.subtleTintFill)
                .frame(width: size, height: size)
                .padding(.top, rise)
            Canvas { context, _ in
                context.withCGContext { ctx in
                    let rect = CGRect(
                        x: size / 2 - FawnFacePainter.centroidX * cell, y: 0,
                        width: CGFloat(FawnFacePainter.columns) * cell, height: CGFloat(FawnFacePainter.rows) * cell
                    )
                    // 圆内与圆心以上两块分别裁切（合成一条路径会因绕行方向互相挖空），重叠处同色重画
                    for clip in [CGPath(ellipseIn: circle, transform: nil), CGPath(rect: CGRect(x: 0, y: 0, width: size, height: circle.midY), transform: nil)] {
                        ctx.saveGState()
                        ctx.addPath(clip)
                        ctx.clip()
                        FawnFacePainter.drawCharacter(in: ctx, rect: rect)
                        ctx.restoreGState()
                    }
                }
            }
            .frame(width: size, height: size + rise)
        }
        // 画布向上扩出鹿角伸出的高度，再上移回去，让圆底与头像位重合
        .frame(width: size, height: size + rise)
        .offset(y: -rise / 2)
        .frame(width: size, height: size)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 圆底与伸出版一致，整只鹿按网格高度缩进圆内（水平按重心居中），超出圆的部分裁掉
    private var fitted: some View {
        let inner = size * Self.fittedScale
        let cell = inner / CGFloat(FawnFacePainter.rows)
        return ZStack {
            Circle()
                .fill(BrandTheme.subtleTintFill)
            Canvas { context, _ in
                context.withCGContext { ctx in
                    FawnFacePainter.drawCharacter(in: ctx, rect: CGRect(
                        x: size / 2 - FawnFacePainter.centroidX * cell, y: size - inner,
                        width: CGFloat(FawnFacePainter.columns) * cell, height: inner
                    ))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 缩进版鹿鹿占头像直径的比例（底边贴住圆底，鹿角留在圆内）
    private static let fittedScale: CGFloat = 0.86

    /// 鹿角伸出圆底顶部的高度，布局时据此预留空间
    public static func rise(for size: CGFloat) -> CGFloat {
        size * (CGFloat(FawnFacePainter.rows) / circleCells - 1)
    }
}

/// Bot 头像：鹿鹿角色、自定义图片（由各端加载后传入）、emoji，或名字首字
public struct BotAvatarView: View {
    let bot: Bot
    let size: CGFloat
    let overflows: Bool
    /// 自定义头像图片（头像为图片路径时由调用方加载）
    let image: Image?

    public init(bot: Bot, size: CGFloat, overflows: Bool = true, image: Image? = nil) {
        self.bot = bot
        self.size = size
        self.overflows = overflows
        self.image = image
    }

    public var body: some View {
        if bot.usesLuluAvatar {
            LuluAvatar(size: size, overflows: overflows)
        } else {
            circleAvatar
        }
    }

    private var circleAvatar: some View {
        Group {
            if let image {
                image
                    .resizable()
                    .scaledToFill()
            } else if let emoji = bot.avatar, !emoji.hasPrefix("/") {
                Circle()
                    .fill(.fill.secondary)
                    .overlay { Text(emoji).font(.system(size: size * 0.56)) }
            } else {
                Circle()
                    .fill(BrandTheme.accent.gradient)
                    .overlay {
                        Text(String(bot.name.prefix(1)).uppercased())
                            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                            .foregroundStyle(BrandTheme.onAccent)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// 自定义头像图片的加载入口：各端在启动时注册（Mac 读本机或远程缓存文件），未注册或加载不到时显示首字
@MainActor
public enum BotAvatarImages {
    public static var load: ((String) -> Image?)?
}

/// Bot 圆形头像：图片、emoji，或品牌色底的首字
public struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28
    /// 鹿鹿角色头像是否允许耳朵、鹿角伸出头像位（玻璃控件内、渲染成位图时需关闭，否则会被盖住或裁掉）
    var overflows = true

    public init(bot: Bot, size: CGFloat = 28, overflows: Bool = true) {
        self.bot = bot
        self.size = size
        self.overflows = overflows
    }

    public var body: some View {
        let image = bot.avatar.flatMap { path in path.hasPrefix("/") ? BotAvatarImages.load?(path) : nil }
        BotAvatarView(bot: bot, size: size, overflows: overflows, image: image)
    }
}
