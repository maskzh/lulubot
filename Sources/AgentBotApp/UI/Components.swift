import AppKit
import AgentBotCore
import SwiftUI

/// 缓存本地头像图片，避免视图刷新时反复读盘解码
@MainActor
private enum AvatarImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(at path: String) -> NSImage? {
        if let cached = cache[path] { return cached }
        guard let loaded = NSImage(contentsOfFile: path) else { return nil }
        cache[path] = loaded
        return loaded
    }
}

/// Bot 圆形头像：图片、emoji，或品牌色底的首字
struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28
    /// 鹿鹿角色头像是否允许耳朵、鹿角伸出头像位（玻璃控件内、渲染成位图时需关闭，否则会被盖住或裁掉）
    var overflows = true

    var body: some View {
        if bot.usesLuluAvatar {
            LuluAvatar(size: size, overflows: overflows)
        } else {
            circleAvatar
        }
    }

    private var circleAvatar: some View {
        Group {
            if let path = bot.avatar, path.hasPrefix("/"), let image = AvatarImageCache.image(at: path) {
                Image(nsImage: image)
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

/// 外部 Agent 品牌图标（矢量绘制 Claude Code / Codex / Antigravity 专属标识）
struct AgentBrandIcon: View {
    let agent: ExternalAgent
    var size: CGFloat = 22

    var body: some View {
        switch brandKind {
        case .claude:
            ZStack {
                Circle()
                    .fill(Color(red: 0.85, green: 0.47, blue: 0.34))
                ClaudeSparkShape()
                    .fill(.white)
                    .padding(size * 0.17)
            }
            .frame(width: size, height: size)

        case .codex:
            ZStack {
                Circle()
                    .fill(Color(red: 0.14, green: 0.15, blue: 0.17))
                Circle()
                    .strokeBorder(.white.opacity(0.16), lineWidth: DS.Stroke.hairline)
                OpenAIKnotShape()
                    .stroke(.white, style: StrokeStyle(lineWidth: max(1.15, size * 0.068), lineCap: .round, lineJoin: .round))
                    .padding(size * 0.19)
            }
            .frame(width: size, height: size)

        case .antigravity:
            ZStack {
                Circle()
                    .fill(.background)
                Circle()
                    .strokeBorder(DS.Stroke.controlBorder, lineWidth: DS.Stroke.hairline)
                AntigravityMarkShape()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(red: 0.26, green: 0.52, blue: 0.96),
                                Color(red: 0.20, green: 0.66, blue: 0.33),
                                Color(red: 0.98, green: 0.74, blue: 0.02),
                                Color(red: 0.92, green: 0.26, blue: 0.21),
                                Color(red: 0.26, green: 0.52, blue: 0.96)
                            ],
                            center: .center
                        )
                    )
                    .padding(size * 0.18)
            }
            .frame(width: size, height: size)

        case .generic:
            ZStack {
                Circle()
                    .fill(BrandTheme.accent.opacity(0.16))
                Image(systemName: "terminal")
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(BrandTheme.accent)
            }
            .frame(width: size, height: size)
        }
    }

    private enum BrandKind {
        case claude, codex, antigravity, generic
    }

    private var brandKind: BrandKind {
        let key = "\(agent.id) \(agent.name)".lowercased()
        if key.contains("claude") { return .claude }
        if key.contains("codex") || key.contains("openai") { return .codex }
        if key.contains("agy") || key.contains("antigravity") { return .antigravity }
        switch agent.integration {
        case .claudeCode: return .claude
        case .codex: return .codex
        case .agy: return .antigravity
        }
    }
}

/// Anthropic Claude 标志性放射星芒矢量图形
private struct ClaudeSparkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let spokes = 12
        var path = Path()
        // 中心核
        let hubR = r * 0.26
        path.addEllipse(in: CGRect(x: c.x - hubR, y: c.y - hubR, width: hubR * 2, height: hubR * 2))
        // 12 条长短交替的细长光瓣（贴合 Claude 星芒韵律）
        for i in 0..<spokes {
            let angle = (Double(i) / Double(spokes)) * (.pi * 2) - .pi / 2 + 0.14
            let lengthFactor: CGFloat = (i % 2 == 0) ? 1.0 : 0.80
            let tipR = r * lengthFactor
            let baseW = r * 0.125
            let tipW = r * 0.055
            let dx = CGFloat(cos(angle))
            let dy = CGFloat(sin(angle))
            let px = -dy
            let py = dx

            let start = CGPoint(x: c.x + dx * (hubR * 0.55), y: c.y + dy * (hubR * 0.55))
            let end = CGPoint(x: c.x + dx * tipR, y: c.y + dy * tipR)

            path.move(to: CGPoint(x: start.x + px * baseW, y: start.y + py * baseW))
            path.addLine(to: CGPoint(x: end.x + px * tipW, y: end.y + py * tipW))
            path.addArc(
                center: end,
                radius: tipW,
                startAngle: .radians(angle + .pi / 2),
                endAngle: .radians(angle - .pi / 2),
                clockwise: true
            )
            path.addLine(to: CGPoint(x: start.x - px * baseW, y: start.y - py * baseW))
            path.closeSubpath()
        }
        return path
    }
}

/// OpenAI / Codex 六瓣互锁花结矢量图形
private struct OpenAIKnotShape: Shape {
    func path(in rect: CGRect) -> Path {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        let loopRadius = r * 0.44
        let ringRadius = r * 0.50
        var path = Path()
        for i in 0..<6 {
            let angle = Double(i) * (.pi / 3) - .pi / 2
            let lc = CGPoint(
                x: c.x + CGFloat(cos(angle)) * ringRadius,
                y: c.y + CGFloat(sin(angle)) * ringRadius
            )
            path.addArc(
                center: lc,
                radius: loopRadius,
                startAngle: .radians(angle - .pi * 0.72),
                endAngle: .radians(angle + .pi * 0.52),
                clockwise: false
            )
        }
        return path
    }
}

/// Google Antigravity 标志性拱形上升「A」弧标
private struct AntigravityMarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let ox = rect.minX
        let oy = rect.minY
        var path = Path()
        // 外轮廓：从左下角平滑拱起至顶部圆峰，再落向右下角
        path.move(to: CGPoint(x: ox + w * 0.10, y: oy + h * 0.88))
        path.addCurve(
            to: CGPoint(x: ox + w * 0.50, y: oy + h * 0.08),
            control1: CGPoint(x: ox + w * 0.22, y: oy + h * 0.52),
            control2: CGPoint(x: ox + w * 0.34, y: oy + h * 0.08)
        )
        path.addCurve(
            to: CGPoint(x: ox + w * 0.90, y: oy + h * 0.88),
            control1: CGPoint(x: ox + w * 0.66, y: oy + h * 0.08),
            control2: CGPoint(x: ox + w * 0.78, y: oy + h * 0.52)
        )
        // 右下圆润收尾
        path.addQuadCurve(
            to: CGPoint(x: ox + w * 0.74, y: oy + h * 0.90),
            control: CGPoint(x: ox + w * 0.85, y: oy + h * 0.96)
        )
        // 内拱：反重力上扬弧线
        path.addCurve(
            to: CGPoint(x: ox + w * 0.50, y: oy + h * 0.44),
            control1: CGPoint(x: ox + w * 0.65, y: oy + h * 0.66),
            control2: CGPoint(x: ox + w * 0.59, y: oy + h * 0.44)
        )
        path.addCurve(
            to: CGPoint(x: ox + w * 0.26, y: oy + h * 0.90),
            control1: CGPoint(x: ox + w * 0.41, y: oy + h * 0.44),
            control2: CGPoint(x: ox + w * 0.35, y: oy + h * 0.66)
        )
        // 左下圆润收尾
        path.addQuadCurve(
            to: CGPoint(x: ox + w * 0.10, y: oy + h * 0.88),
            control: CGPoint(x: ox + w * 0.15, y: oy + h * 0.96)
        )
        path.closeSubpath()
        return path
    }
}

/// 头像右下角的徽标：处理中（呼吸）/ 等待处理时显示状态圆点，其余时候 Lead 显示星标（两者共用同一位置）
struct BotStatusBadge: View {
    let state: BotRuntimeState
    let avatarSize: CGFloat
    var isLead = false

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

    var body: some View {
        if state == .working || state == .blocked {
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
                .stroke(.background, style: StrokeStyle(lineWidth: size * Self.starRounding + Self.starCutout * 2, lineJoin: .round))
            StarShape().fill(BrandTheme.accent)
            StarShape().stroke(BrandTheme.accent, style: rounding)
        }
        .padding(size * Self.starRounding / 2 + Self.starCutout)
        .frame(width: size, height: size)
        .accessibilityLabel("Lead")
    }

    private var dot: some View {
        ZStack {
            Circle().fill(.background)
            // 工作中：圆点在镂空圈内缓慢呼吸（明暗与大小起伏），不越出徽标范围
            if state == .working, !reduceMotion {
                TimelineView(.animation) { context in
                    let phase = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: Self.breathPeriod) / Self.breathPeriod
                    let level = (1 + cos(phase * 2 * .pi)) / 2
                    innerDot
                        .scaleEffect(Self.breathMinScale + (1 - Self.breathMinScale) * level)
                        .opacity(Self.breathMinOpacity + (1 - Self.breathMinOpacity) * level)
                }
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

/// 梅花鹿斑点装饰：围绕中心主体（头像、图标）的一圈淡焦糖光晕，两侧散落大小深浅不一的斑点，
/// 呼应鹿鹿额头的斑点。只作点缀，不参与交互；区域为正方形，主体居中
struct FawnSpots: View {
    /// 斑点：相对区域中心的偏移、直径（占区域边长）与不透明度；
    /// 手工排布成左右不对称、大小深浅不一的散落感，避开中间图标（|dx| ≥ 0.27）与下方标题（dy ≤ 0.1）
    private static let spots: [(dx: CGFloat, dy: CGFloat, d: CGFloat, opacity: Double)] = [
        (-0.36, -0.16, 0.068, 0.32), (-0.43, -0.02, 0.04, 0.2), (-0.3, 0.05, 0.032, 0.38),
        (-0.27, -0.27, 0.026, 0.16), (-0.46, -0.21, 0.022, 0.12),
        (0.34, -0.2, 0.058, 0.26), (0.41, -0.06, 0.036, 0.36), (0.3, 0.04, 0.045, 0.18),
        (0.28, -0.31, 0.022, 0.3), (0.46, 0.06, 0.024, 0.14)
    ]
    /// 光晕直径（占区域边长）与中心不透明度
    private static let haloDiameter: CGFloat = 0.62
    private static let haloOpacity: Double = 0.16

    var body: some View {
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


extension BotRuntimeState {
    var color: Color {
        switch self {
        case .idle: return .green
        case .working: return BrandTheme.accent
        case .blocked: return .orange
        case .running: return BrandTheme.accent
        case .offline: return .secondary
        }
    }
}

/// 聊天中的时间显示规则（对齐「信息」App）
enum ChatTimeFormat {
    /// 两条消息间隔超过该时长时插入时间分隔
    static let separatorGap: TimeInterval = 30 * 60

    /// 对话内时间分隔：「今天 14:32」/「Today 2:32 PM」
    static func separator(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = L10n.locale
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened).locale(locale))
        if calendar.isDateInToday(date) { return L("今天 \(time)", "Today \(time)") }
        if calendar.isDateInYesterday(date) { return L("昨天 \(time)", "Yesterday \(time)") }
        return date.formatted(Date.FormatStyle().month().day().weekday(.wide).hour().minute().locale(locale))
    }
}

/// 统一自动换行的流式布局（媒体卡片组与气泡内联微胶囊混排共用；超宽子视图自动按容器宽折行不溢出）
struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    init(alignment: HorizontalAlignment = .leading, spacing: CGFloat = 6) {
        self.alignment = alignment
        self.horizontalSpacing = spacing
        self.verticalSpacing = spacing
    }

    init(alignment: HorizontalAlignment = .leading, horizontalSpacing: CGFloat, verticalSpacing: CGFloat) {
        self.alignment = alignment
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrange(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + verticalSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: min(width, maxWidth), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - row.width
            case .center: x = bounds.midX - row.width / 2
            default: x = bounds.minX
            }
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct PlacedItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [PlacedItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let finiteLimit = maxWidth.isFinite && maxWidth > 0 ? maxWidth : CGFloat.infinity

        for index in subviews.indices {
            let natural = subviews[index].sizeThatFits(.unspecified)
            let itemSize = natural.width > finiteLimit
                ? subviews[index].sizeThatFits(ProposedViewSize(width: finiteLimit, height: nil))
                : natural
            let needed = current.items.isEmpty ? itemSize.width : current.width + horizontalSpacing + itemSize.width
            if needed > finiteLimit, !current.items.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? itemSize.width : current.width + horizontalSpacing + itemSize.width
            current.height = max(current.height, itemSize.height)
            current.items.append(PlacedItem(index: index, size: itemSize))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
