import LuluBotCore
import SwiftUI

/// 头像右下角的徽标：处理中（呼吸）/ 等待处理时显示状态圆点，其余时候 Lead 显示星标（两者共用同一位置）
public struct BotStatusBadge: View {
    let state: BotRuntimeState
    let avatarSize: CGFloat
    var isLead = false
    var showsIdleState = false

    public init(state: BotRuntimeState, avatarSize: CGFloat, isLead: Bool = false, showsIdleState: Bool = false) {
        self.state = state
        self.avatarSize = avatarSize
        self.isLead = isLead
        self.showsIdleState = showsIdleState
    }

    /// 状态圆点直径占头像的比例
    private static let dotRatio: CGFloat = 0.28
    /// 状态圆点最小直径（小头像上也看得清）
    private static let minDotSize: CGFloat = 8
    /// 镂空描边占徽标直径的比例（大小头像视觉一致）
    private static let cutoutRatio: CGFloat = 0.16
    /// Lead 星标外接圆直径相对状态圆点的倍数（星形面积小，略放大才与圆点视觉等重）
    private static let starScale: CGFloat = 1.2
    /// 星标镂空描边宽度（pt）：细细一圈，与背景分开即可
    private static let starCutout: CGFloat = 1.5
    /// 星标角的圆润程度（同色描边宽度，占星标直径）
    private static let starRounding: CGFloat = 0.1
    /// 工作中呼吸一个周期的时长（秒）
    private static let breathPeriod: TimeInterval = 1.6
    /// 呼吸时圆点最暗的不透明度
    private static let breathMinOpacity: Double = 0.35
    /// 呼吸时圆点最小的缩放
    private static let breathMinScale: CGFloat = 0.8

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var dotSize: CGFloat { max(Self.minDotSize, avatarSize * Self.dotRatio) }

    public var body: some View {
        if showsIdleState || state == .working || state == .blocked {
            dot.offset(edgeOffset(for: dotSize))
        } else if isLead {
            star.offset(edgeOffset(for: dotSize * Self.starScale))
        }
    }

    /// Lead 星标：焦糖色圆角五角星，外圈一道细镂空
    private var star: some View {
        let size = dotSize * Self.starScale
        let rounding = StrokeStyle(lineWidth: size * Self.starRounding, lineJoin: .round)
        return ZStack {
            StarShape()
                .stroke(.regularMaterial, style: StrokeStyle(lineWidth: size * Self.starRounding + Self.starCutout * 2, lineJoin: .round))
            StarShape().fill(BrandTheme.accent)
            StarShape().stroke(BrandTheme.accent, style: rounding)
        }
        .padding(size * Self.starRounding / 2 + Self.starCutout)
        .frame(width: size, height: size)
        .accessibilityLabel("Lead")
    }

    private var dot: some View {
        ZStack {
            Circle().fill(.regularMaterial)
            // 工作中：圆点在镂空圈内缓慢呼吸（明暗与大小起伏），不越出徽标范围；用 Core Animation，避免整窗逐帧更新
            if state == .working, !reduceMotion {
                BreathingDot(color: state.color, period: Self.breathPeriod, minOpacity: Float(Self.breathMinOpacity), minScale: Self.breathMinScale)
                    .padding(dotSize * Self.cutoutRatio)
            } else {
                innerDot
            }
        }
        .frame(width: dotSize, height: dotSize)
    }

    /// 镂空圈内的彩色实心圆
    private var innerDot: some View {
        Circle()
            .fill(state.color)
            .padding(dotSize * Self.cutoutRatio)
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
        case .idle: return .green
        case .working: return BrandTheme.accent
        case .blocked: return .orange
        case .running: return BrandTheme.accent
        case .offline: return .secondary
        }
    }
}
