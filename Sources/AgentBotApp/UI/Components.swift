import AppKit
import AgentBotCore
import SwiftUI

/// 全局品牌色定义（克制的深青色，避免亮荧光青刺眼）：统一供主要 CTA、选中态、光标与气泡轻底色复用
enum BrandTheme {
    static let accent = Color(red: 0.08, green: 0.63, blue: 0.64)
    nonisolated static var nsAccent: NSColor { NSColor(srgbRed: 0.08, green: 0.63, blue: 0.64, alpha: 1) }
}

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

/// Bot 圆形首字头像（按 id 稳定配色）
struct BotAvatar: View {
    let bot: Bot
    var size: CGFloat = 28

    private static let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green]

    var body: some View {
        let seed = bot.id.unicodeScalars.reduce(0) { $0 + Int($1.value) }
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
                    .fill(Self.palette[seed % Self.palette.count].gradient)
                    .overlay {
                        Text(String(bot.name.prefix(1)).uppercased())
                            .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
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
                    .strokeBorder(.white.opacity(0.16), lineWidth: 0.75)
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
                    .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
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

/// 头像右下角的运行状态圆点（只在处理中 / 等待你处理时显示，空闲与未启动不打扰）
struct BotStatusBadge: View {
    let state: BotRuntimeState
    let avatarSize: CGFloat

    var body: some View {
        if state == .working || state == .blocked {
            Circle()
                .fill(state.color)
                .frame(width: avatarSize * 0.3, height: avatarSize * 0.3)
                .overlay(Circle().strokeBorder(.background, lineWidth: 1.5))
        }
    }
}

extension BotRuntimeState {
    var color: Color {
        switch self {
        case .idle: return .green
        case .working: return .blue
        case .blocked: return .orange
        case .running: return .blue
        case .offline: return .secondary
        }
    }
}

/// 聊天中的时间显示规则（对齐「信息」App）
enum ChatTimeFormat {
    /// 两条消息间隔超过该时长时插入时间分隔
    static let separatorGap: TimeInterval = 30 * 60

    /// 侧边栏短格式：今天显示时刻，昨天显示「昨天」，一周内显示星期，更早显示日期
    static func short(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) {
            return "昨天"
        }
        if let days = calendar.dateComponents([.day], from: date, to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }

    /// 对话内时间分隔：「今天 14:32」「昨天 09:10」「11月20日 周四 09:10」
    static func separator(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "今天 \(time)" }
        if calendar.isDateInYesterday(date) { return "昨天 \(time)" }
        return date.formatted(.dateTime.month().day().weekday(.wide).hour().minute())
    }
}

/// 自动换行的流式布局（用于消息附带的上下文标签）
struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + spacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - row.width
            case .center: x = bounds.midX - row.width / 2
            default: x = bounds.minX
            }
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            if needed > width, !current.indices.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.indices.isEmpty ? size.width : current.width + spacing + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
