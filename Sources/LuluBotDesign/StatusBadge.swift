import LuluBotCore
import SwiftUI

/// 头像右下角徽标的最终展示类型（严格按优先级：工作中 > 阻塞等待 > 未读数字胶囊 > 空闲态圆点 > Lead 星标 > 无）
public enum BotStatusBadgeKind: Equatable, Sendable {
    case working
    case blocked
    case unread(Int)
    case lead
    case idle
    case offline
    case none

    /// 按状态与未读数决策唯一展示徽标（工作中与未读同位，工作中与阻塞优先级高于未读）
    public static func resolve(
        state: BotRuntimeState,
        unreadCount: Int = 0,
        isLead: Bool = false,
        showsIdleState: Bool = false
    ) -> BotStatusBadgeKind {
        if state == .working { return .working }
        if state == .blocked { return .blocked }
        if unreadCount > 0 { return .unread(unreadCount) }
        if showsIdleState {
            switch state {
            case .idle: return .idle
            case .running: return .working
            case .offline: return .offline
            case .working, .blocked: break
            }
        }
        if isLead { return .lead }
        return .none
    }
}

/// 紧凑红底白字未读数字胶囊（`1–99+`，供 iOS 列表行尾与聊天页「回到底部」外侧共用）
public struct UnreadCountBadge: View {
    /// 单次展示的未读计数上限（超过显示 99+）
    public static let maxDisplayCount = 99

    let count: Int

    public init(count: Int) {
        self.count = count
    }

    /// 格式化未读计数文案（超过 99 显示 99+）
    public static func label(for count: Int) -> String {
        count > maxDisplayCount ? "\(maxDisplayCount)+" : "\(count)"
    }

    /// 供系统 TabBar 角标使用的文案：无未读时返回 nil，有未读时返回 `1–99+`
    public static func badgeValue(for count: Int) -> String? {
        count > 0 ? label(for: count) : nil
    }

    /// 供系统 TabBar 角标使用的文案：已激活的 Tab 未读已在页面内展示，不再显示角标
    public static func tabBadgeValue(for count: Int, isSelected: Bool) -> String? {
        isSelected ? nil : badgeValue(for: count)
    }

    public var body: some View {
        let text = Self.label(for: count)
        let isSingleDigit = count < 10
        Text(text)
            .font(.system(size: DS.Control.unreadBadgeFontSize, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, isSingleDigit ? 0 : DS.Control.unreadBadgeHorizontalPadding)
            .frame(minWidth: DS.Control.unreadBadgeHeight, minHeight: DS.Control.unreadBadgeHeight)
            .background(DS.StatusColor.notificationBadge, in: Capsule())
            .fixedSize()
            .accessibilityLabel(L("\(text) 条未读消息", "\(text) unread messages"))
    }
}

extension View {
    /// 头像右下角的徽标（Mac 与 iOS 所有头像共用）：按「工作中 > 阻塞等待 > 未读数字胶囊 > Lead 星标」同位展示。
    /// 徽标周围从头像上真正镂空一圈（透出背后的任何背景），位置与描边在各处一致；
    /// inset：头像外面还包了一圈（如侧栏选中环）时，向内收回的距离，保持以头像圆周定位
    public func botStatusBadge(
        state: BotRuntimeState,
        avatarSize: CGFloat,
        isLead: Bool = false,
        unreadCount: Int = 0,
        showsIdleState: Bool = false,
        inset: CGFloat = 0
    ) -> some View {
        modifier(BotStatusBadgeModifier(
            badge: BotStatusBadge(
                kind: BotStatusBadgeKind.resolve(
                    state: state,
                    unreadCount: unreadCount,
                    isLead: isLead,
                    showsIdleState: showsIdleState
                ),
                avatarSize: avatarSize
            ),
            inset: inset
        ))
    }
}

struct BotStatusBadgeModifier: ViewModifier {
    let badge: BotStatusBadge
    let inset: CGFloat

    /// 是否需要套镂空遮罩与徽标叠加层（无徽标时直接返回内容，跳过离屏遮罩）
    static func showsBadge(_ kind: BotStatusBadgeKind) -> Bool {
        kind != .none
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if Self.showsBadge(badge.kind) {
            content
                .mask {
                    ZStack {
                        Rectangle()
                        Color.clear.overlay(alignment: .bottomTrailing) {
                            badge.cutout
                                .offset(x: -inset, y: -inset)
                                .blendMode(.destinationOut)
                        }
                    }
                    .compositingGroup()
                }
                .overlay(alignment: .bottomTrailing) {
                    badge.offset(x: -inset, y: -inset)
                }
        } else {
            content
        }
    }
}

/// 徽标本体（圆点、未读数字胶囊或星标；镂空由 botStatusBadge 在头像上完成）
struct BotStatusBadge: View {
    let kind: BotStatusBadgeKind
    let avatarSize: CGFloat

    /// 状态圆点直径占头像的比例
    private static let dotRatio: CGFloat = 0.28
    /// 状态圆点最小直径（小头像上也看得清）
    private static let minDotSize: CGFloat = 8
    /// 镂空宽度占圆点直径的比例（圆点、胶囊与星标共用，大小头像视觉一致）
    private static let cutoutRatio: CGFloat = 0.16
    /// Lead 星标外接圆直径相对状态圆点的倍数（星形面积小，略放大才与圆点视觉等重）
    private static let starScale: CGFloat = 1.2
    /// 星标角的圆润程度（同色描边宽度，占星标直径）
    private static let starRounding: CGFloat = 0.1
    /// 头像右下角未读胶囊高度相对状态圆点的倍数（保证数字清晰可读且不喧宾夺主）
    private static let unreadCapsuleScale: CGFloat = 1.15
    /// 头像右下角未读胶囊字号占胶囊内径的比例
    private static let unreadFontRatio: CGFloat = 0.64
    /// 头像右下角未读胶囊多位数水平内边距占胶囊内径的比例
    private static let unreadHorizontalPaddingRatio: CGFloat = 0.30
    /// 星标配色仿 ⭐ emoji：上浅下深的金黄渐变（不用品牌色）
    private static let starFill = LinearGradient(
        colors: [Color(red: 1.0, green: 0.85, blue: 0.2), Color(red: 1.0, green: 0.68, blue: 0.0)],
        startPoint: .top,
        endPoint: .bottom
    )
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dotSize: CGFloat { max(Self.minDotSize, avatarSize * Self.dotRatio) }
    private var cutoutWidth: CGFloat { dotSize * Self.cutoutRatio }
    private var starSize: CGFloat { dotSize * Self.starScale }
    private var unreadOuterHeight: CGFloat { max(DS.Control.unreadBadgeHeight + cutoutWidth * 2, dotSize * Self.unreadCapsuleScale) }
    private var unreadInnerHeight: CGFloat { unreadOuterHeight - cutoutWidth * 2 }

    private var dotColor: Color? {
        switch kind {
        case .working: return DS.StatusColor.working
        case .blocked: return DS.StatusColor.blocked
        case .idle: return DS.StatusColor.idle
        case .offline: return DS.StatusColor.offline
        case .unread, .lead, .none: return nil
        }
    }

    var body: some View {
        if let dotColor {
            dot(color: dotColor, breathes: kind == .working)
                .offset(edgeOffset(for: dotSize))
        } else if case .unread(let count) = kind {
            unreadCapsule(count: count)
                .offset(edgeOffset(for: unreadOuterHeight))
        } else if kind == .lead {
            star.offset(edgeOffset(for: starSize))
                .accessibilityLabel(L("总管", "Lead"))
        }
    }

    /// 要从头像上镂空的形状：圆点为圆，未读数字为同尺寸外扩胶囊，星标为外扩星形
    @ViewBuilder
    var cutout: some View {
        if dotColor != nil {
            Circle()
                .frame(width: dotSize, height: dotSize)
                .offset(edgeOffset(for: dotSize))
        } else if case .unread(let count) = kind {
            unreadCapsuleCutout(count: count)
                .offset(edgeOffset(for: unreadOuterHeight))
        } else if kind == .lead {
            ZStack {
                StarShape().fill()
                StarShape().stroke(style: StrokeStyle(lineWidth: starSize * Self.starRounding + cutoutWidth * 2, lineJoin: .round))
            }
            .padding(starPadding)
            .frame(width: starSize, height: starSize)
            .offset(edgeOffset(for: starSize))
        }
    }

    /// 星形距外框的留白：容下圆角描边与镂空
    private var starPadding: CGFloat { starSize * Self.starRounding / 2 + cutoutWidth }

    /// 头像右下角未读数字胶囊（红底白字，外留 `cutoutWidth` 透明环与镂空严格重合）
    private func unreadCapsule(count: Int) -> some View {
        let text = UnreadCountBadge.label(for: count)
        let isSingleDigit = count < 10
        return Text(text)
            .font(.system(size: unreadInnerHeight * Self.unreadFontRatio, weight: .bold).monospacedDigit())
            .foregroundStyle(.white)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, isSingleDigit ? 0 : unreadInnerHeight * Self.unreadHorizontalPaddingRatio)
            .frame(minWidth: unreadInnerHeight, minHeight: unreadInnerHeight)
            .background(DS.StatusColor.notificationBadge, in: Capsule())
            .padding(cutoutWidth)
            .accessibilityLabel(L("\(text) 条未读消息", "\(text) unread messages"))
    }

    /// 与 `unreadCapsule` 严格同尺寸的外扩胶囊镂空形状
    private func unreadCapsuleCutout(count: Int) -> some View {
        let text = UnreadCountBadge.label(for: count)
        let isSingleDigit = count < 10
        return Text(text)
            .font(.system(size: unreadInnerHeight * Self.unreadFontRatio, weight: .bold).monospacedDigit())
            .hidden()
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, isSingleDigit ? 0 : unreadInnerHeight * Self.unreadHorizontalPaddingRatio)
            .frame(minWidth: unreadInnerHeight, minHeight: unreadInnerHeight)
            .padding(cutoutWidth)
            .background(Color.black, in: Capsule())
    }

    /// Lead 星标：金黄色圆角五角星
    private var star: some View {
        ZStack {
            StarShape().fill()
            StarShape().stroke(style: StrokeStyle(lineWidth: starSize * Self.starRounding, lineJoin: .round))
        }
        .foregroundStyle(Self.starFill)
        .padding(starPadding)
        .frame(width: starSize, height: starSize)
    }

    /// 镂空圈内的彩色圆点；工作中缓慢呼吸（明暗与大小起伏），用 Core Animation，避免整窗逐帧更新
    private func dot(color: Color, breathes: Bool) -> some View {
        Group {
            if breathes, !reduceMotion {
                BreathingDot.standard(color: color)
            } else {
                Circle().fill(color)
            }
        }
        .padding(cutoutWidth)
        .frame(width: dotSize, height: dotSize)
    }

    /// 徽标以 bottomTrailing 对齐叠在头像上时，让其圆心落在头像右下 45° 的圆周上
    private func edgeOffset(for badgeSize: CGFloat) -> CGSize {
        let radius = avatarSize / 2
        let inset = badgeSize / 2 - radius * (1 - 1 / 2.squareRoot())
        return CGSize(width: inset, height: inset)
    }
}

/// 五角星（尖角朝上，内外半径比取标准五角星）
private struct StarShape: Shape {
    /// 内凹点半径占外接圆半径的比例
    private static let innerRatio: CGFloat = 0.5
    /// 五角星视觉重心偏上，整体下移的距离（占外接圆半径），让它在外接圆里看起来居中
    private static let opticalShift: CGFloat = 0.08

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let shift = outer * Self.opticalShift
        return Path { path in
            for index in 0..<10 {
                let radius = index.isMultiple(of: 2) ? outer : outer * Self.innerRatio
                let angle = -CGFloat.pi / 2 + CGFloat(index) * .pi / 5
                let point = CGPoint(x: center.x + radius * cos(angle), y: center.y + shift + radius * sin(angle))
                index == 0 ? path.move(to: point) : path.addLine(to: point)
            }
            path.closeSubpath()
        }
    }
}

extension BotRuntimeState {
    /// 状态圆点颜色
    public var color: Color {
        switch self {
        case .idle: return DS.StatusColor.idle
        case .working, .running: return DS.StatusColor.working
        case .blocked: return DS.StatusColor.blocked
        case .offline: return DS.StatusColor.offline
        }
    }
}
