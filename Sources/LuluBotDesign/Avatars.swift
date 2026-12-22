import LuluBotClient
import LuluBotCore
import SwiftUI

/// 鹿鹿角色头像（图形定义见 FawnFacePainter）：与其他 Bot 同尺寸的浅品牌色圆底，脖子底边落在圆底下沿，
/// 下半身按圆裁切，上半身（鹿角、耳朵、吻部）不裁；整只按底边略缩，鹿角不伸出头像位（玻璃控件、位图里都不会被盖住或裁掉）
public struct LuluAvatar: View {
    let size: CGFloat

    public init(size: CGFloat) {
        self.size = size
    }

    /// 圆底直径折合的网格格数：鹿鹿 28 行比圆底略高，鹿角伸出上沿约 2%
    private static let circleCells: CGFloat = 27.5

    public var body: some View {
        // 鹿角伸出圆底上沿的那一点高度收回来：整体按底边缩到头像位内
        character.scaleEffect(size / (size + Self.rise(for: size)), anchor: .bottom)
    }

    /// 圆底与头像位重合、鹿角伸出上沿的原始画法
    private var character: some View {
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

    /// 鹿角伸出圆底顶部的高度，布局时据此预留空间
    private static func rise(for size: CGFloat) -> CGFloat {
        size * (CGFloat(FawnFacePainter.rows) / circleCells - 1)
    }
}

/// Bot 头像：鹿鹿角色、自定义图片（由各端加载后传入）、emoji，或名字首字
public struct BotAvatarView: View {
    /// emoji 字号占头像直径的默认比例
    public static let defaultEmojiScale: CGFloat = 0.56
    let bot: Bot
    let size: CGFloat
    /// 自定义头像图片（头像为图片路径时由调用方加载）
    let image: Image?
    /// emoji 字号占头像直径的比例（小头像可调小，避免 emoji 视觉上撑满圆圈）
    let emojiScale: CGFloat

    public init(bot: Bot, size: CGFloat, image: Image? = nil, emojiScale: CGFloat = Self.defaultEmojiScale) {
        self.bot = bot
        self.size = size
        self.image = image
        self.emojiScale = emojiScale
    }

    public var body: some View {
        if bot.usesLuluAvatar {
            LuluAvatar(size: size)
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
                    .fill(DS.Surface.avatarNeutralFill)
                    .overlay { Text(emoji).font(.system(size: size * emojiScale)) }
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
    /// 单服兼容加载入口
    public static var load: ((String) -> Image?)?
    /// 按连接隔离的加载入口（多服优先使用，接收当前视图环境中的 RemoteFiles）
    public static var loadForFiles: ((String, RemoteFiles) -> Image?)?
}

/// Bot 头像（Mac 与 iOS 所有 Bot 头像都用它）：鹿鹿角色、图片、emoji，或品牌色底的首字；
/// 传入 status 时右下角带徽标：工作中 > 阻塞等待 > 未读数字胶囊 > Lead 星标
public struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28
    var status: BotRuntimeState?
    var unreadCount: Int = 0
    var emojiScale: CGFloat = BotAvatarView.defaultEmojiScale
    @Environment(\.remoteFiles) private var remoteFiles

    public init(
        bot: Bot,
        size: CGFloat = 28,
        status: BotRuntimeState? = nil,
        unreadCount: Int = 0,
        emojiScale: CGFloat = BotAvatarView.defaultEmojiScale
    ) {
        self.bot = bot
        self.size = size
        self.status = status
        self.unreadCount = unreadCount
        self.emojiScale = emojiScale
    }

    public var body: some View {
        let image = bot.avatar.flatMap { path -> Image? in
            guard path.hasPrefix("/") else { return nil }
            return BotAvatarImages.loadForFiles?(path, remoteFiles) ?? BotAvatarImages.load?(path)
        }
        if let status {
            BotAvatarView(bot: bot, size: size, image: image, emojiScale: emojiScale)
                .botStatusBadge(state: status, avatarSize: size, isLead: bot.isLead, unreadCount: unreadCount)
        } else if unreadCount > 0 {
            BotAvatarView(bot: bot, size: size, image: image, emojiScale: emojiScale)
                .botStatusBadge(state: .idle, avatarSize: size, isLead: bot.isLead, unreadCount: unreadCount)
        } else {
            BotAvatarView(bot: bot, size: size, image: image, emojiScale: emojiScale)
        }
    }
}
