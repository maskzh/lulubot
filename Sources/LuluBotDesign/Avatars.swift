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
///
/// **稳定比例不变量**：emoji 相对圆形背景的视觉留白始终与首页大头像对齐，由 `emojiScale(for:)` 按尺寸自动收敛
/// （小头像 `<= DS.Avatar.md` 取 `0.44`，大头像 `>= DS.Avatar.xl` 取 `0.56`，中间线性过渡），调用方无需也不应手调比例。
public struct BotAvatarView: View {
    /// 大头像（`>= DS.Avatar.xl`，含 iOS 首页 48pt 列表头像）emoji 字号占圆形直径的比例
    public static let defaultEmojiScale: CGFloat = 0.56
    /// 小头像（`<= DS.Avatar.md`）emoji 字号占圆形直径的比例：补偿 Apple Color Emoji 小字号光学偏大，使圆形留白比例与首页一致
    public static let compactEmojiScale: CGFloat = 0.44
    /// 按头像圆形直径返回与首页视觉留白一致的 emoji 缩放比例
    public static func emojiScale(for size: CGFloat) -> CGFloat {
        let lower = DS.Avatar.md
        let upper = DS.Avatar.xl
        if size <= lower { return compactEmojiScale }
        if size >= upper { return defaultEmojiScale }
        let progress = (size - lower) / (upper - lower)
        return compactEmojiScale + (defaultEmojiScale - compactEmojiScale) * progress
    }
    let bot: Bot
    let size: CGFloat
    /// 自定义头像图片（头像为图片路径时由调用方加载）
    let image: Image?
    /// emoji 字号占头像直径的比例（默认由 `emojiScale(for:)` 按尺寸自动派生）
    let emojiScale: CGFloat

    public init(bot: Bot, size: CGFloat, image: Image? = nil, emojiScale: CGFloat? = nil) {
        self.bot = bot
        self.size = size
        self.image = image
        self.emojiScale = emojiScale ?? Self.emojiScale(for: size)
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
                AvatarNeutralCircle()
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

/// 头像中性圆底（emoji 头像、+N 溢出、无 Bot 占位共用）：底色加圆内细描边，不改变圆形直径
public struct AvatarNeutralCircle: View {
    public init() {}

    public var body: some View {
        Circle()
            .fill(DS.Surface.avatarNeutralFill)
            .overlay { Circle().strokeBorder(DS.Surface.avatarNeutralBorder, lineWidth: DS.Stroke.hairline) }
    }
}

/// 自定义头像图片的加载入口：各端在启动时注册（Mac 读本机或远程缓存文件），未注册或加载不到时显示首字
@MainActor
public enum BotAvatarImages {
    /// 单服兼容加载入口（路径、解码像素上限）
    public static var load: ((String, Int) -> Image?)?
    /// 按连接隔离的加载入口（多服优先使用，接收当前视图环境中的 RemoteFiles 与解码像素上限）
    public static var loadForFiles: ((String, RemoteFiles, Int) -> Image?)?

    /// 头像按显示尺寸解码的像素上限：直径 × 屏幕倍率（向上取整），避免把大图解码后再在滚动中缩放
    public static func maxPixelSize(forPointSize size: CGFloat, scale: CGFloat) -> Int {
        max(1, Int((size * scale).rounded(.up)))
    }
}

/// Bot 头像（Mac 与 iOS 所有 Bot 头像都用它）：鹿鹿角色、图片、emoji，或品牌色底的首字；
/// 传入 status 时右下角带徽标：工作中 > 阻塞等待 > 未读数字胶囊 > Lead 星标
public struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28
    var status: BotRuntimeState?
    var unreadCount: Int = 0
    var emojiScale: CGFloat?
    @Environment(\.remoteFiles) private var remoteFiles
    @Environment(\.displayScale) private var displayScale

    public init(
        bot: Bot,
        size: CGFloat = 28,
        status: BotRuntimeState? = nil,
        unreadCount: Int = 0,
        emojiScale: CGFloat? = nil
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
            let pixels = BotAvatarImages.maxPixelSize(forPointSize: size, scale: displayScale)
            return BotAvatarImages.loadForFiles?(path, remoteFiles, pixels) ?? BotAvatarImages.load?(path, pixels)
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

/// 叠放成员头像组（Mac 与 iOS 共用稳定组件）：
/// 每个头像保留完整 `avatarSize` 圆形背景，分隔描边画在圆外（`.padding(rimWidth)` + 外层底色圆），
/// 严禁使用 `.strokeBorder` 内缩挤压圆形背景；超出 `maxVisible` 时以同直径外描边正圆展示 `+N` 并与头像统一叠放。
public struct BotAvatarStack: View {
    let bots: [Bot]
    let avatarSize: CGFloat
    let maxVisible: Int
    let rimColor: Color
    let rimWidth: CGFloat

    /// 默认最多展示的头像个数
    public static let defaultMaxVisible = 3

    public init(
        bots: [Bot],
        avatarSize: CGFloat = DS.Avatar.sm,
        maxVisible: Int = Self.defaultMaxVisible,
        rimColor: Color = DS.Surface.groupedCardBackground,
        rimWidth: CGFloat = DS.Avatar.stackedRimWidth
    ) {
        self.bots = bots
        self.avatarSize = avatarSize
        self.maxVisible = maxVisible
        self.rimColor = rimColor
        self.rimWidth = rimWidth
    }

    public var body: some View {
        let visible = Array(bots.prefix(maxVisible))
        let overflow = bots.count - visible.count
        if !visible.isEmpty || overflow > 0 {
            HStack(spacing: -(DS.Spacing.xs + rimWidth)) {
                ForEach(visible) { bot in
                    BotAvatar(bot: bot, size: avatarSize)
                        .padding(rimWidth)
                        .background(rimColor, in: Circle())
                }
                if overflow > 0 {
                    Text("+\(overflow)")
                        .font(.system(size: DS.FontSize.avatarOverflow, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(DS.Typography.compactMetaMinimumScale)
                        .foregroundStyle(.secondary)
                        .frame(width: avatarSize, height: avatarSize)
                        .background { AvatarNeutralCircle() }
                        .padding(rimWidth)
                        .background(rimColor, in: Circle())
                        .accessibilityLabel(L("另有 \(overflow) 位成员", "\(overflow) more members"))
                }
            }
            .fixedSize()
        }
    }
}
