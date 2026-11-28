import AppKit

/// 菜单栏图标：与 App 图标同形的实心气泡机器人（模板图，自动适配浅色/深色菜单栏）
enum MenuBarIcon {
    /// 空闲：实心气泡机器人（眼睛镂空）
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：实心气泡机器人 + 右上角活动圆点
    static let active = make(hasActivityBadge: true)

    /// 画布边长（pt），与系统菜单栏图标一致
    private static let canvas: CGFloat = 18
    /// 天线线条宽度
    private static let lineWidth: CGFloat = 1.4
    /// 头部外框：左、右、上、下
    private static let head = (left: CGFloat(2), right: CGFloat(16), top: CGFloat(5), bottom: CGFloat(14.5))
    /// 头部圆角
    private static let cornerRadius: CGFloat = 3.8
    /// 眼睛尺寸与左右眼中心 x
    private static let eyeSize = CGSize(width: 2, height: 3.6)
    private static let eyeCenters: [CGFloat] = [6.9, 11.1]
    /// 天线顶端圆点
    private static let antennaDot = (center: CGPoint(x: 9, y: 2.2), radius: CGFloat(1.4))

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            NSColor.black.set()
            bubblePath().fill()

            let antenna = NSBezierPath()
            antenna.move(to: NSPoint(x: antennaDot.center.x, y: head.top))
            antenna.line(to: NSPoint(x: antennaDot.center.x, y: antennaDot.center.y + antennaDot.radius))
            antenna.lineWidth = lineWidth
            antenna.stroke()
            NSBezierPath(ovalIn: NSRect(
                x: antennaDot.center.x - antennaDot.radius,
                y: antennaDot.center.y - antennaDot.radius,
                width: antennaDot.radius * 2,
                height: antennaDot.radius * 2
            )).fill()

            // 右上角活动状态小圆点（仅运行中任务时显示）
            if hasActivityBadge {
                NSBezierPath(ovalIn: NSRect(x: 13.8, y: 1.0, width: 3.2, height: 3.2)).fill()
            }

            // 实心主体内镂空眼睛
            NSGraphicsContext.current?.compositingOperation = .clear
            let eyeTop = (head.top + head.bottom - eyeSize.height) / 2
            for x in eyeCenters {
                let rect = NSRect(x: x - eyeSize.width / 2, y: eyeTop, width: eyeSize.width, height: eyeSize.height)
                NSBezierPath(roundedRect: rect, xRadius: eyeSize.width / 2, yRadius: eyeSize.width / 2).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "AgentBot"
        return image
    }

    /// 圆角矩形头部 + 左下角气泡尾巴，作为一条闭合路径
    private static func bubblePath() -> NSBezierPath {
        let (l, r, t, b) = (head.left, head.right, head.top, head.bottom)
        let radius = cornerRadius
        let path = NSBezierPath()
        path.move(to: NSPoint(x: l + radius, y: t))
        path.line(to: NSPoint(x: r - radius, y: t))
        path.appendArc(withCenter: NSPoint(x: r - radius, y: t + radius), radius: radius, startAngle: 270, endAngle: 0)
        path.line(to: NSPoint(x: r, y: b - radius))
        path.appendArc(withCenter: NSPoint(x: r - radius, y: b - radius), radius: radius, startAngle: 0, endAngle: 90)
        // 尾巴：从底边伸出，收回到左下圆角
        path.line(to: NSPoint(x: 7.2, y: b))
        path.line(to: NSPoint(x: 3.9, y: 17))
        path.line(to: NSPoint(x: 4.3, y: b - 0.4))
        path.curve(to: NSPoint(x: l, y: b - radius), controlPoint1: NSPoint(x: l + 0.6, y: b - 1.2), controlPoint2: NSPoint(x: l, y: b - 2.2))
        path.line(to: NSPoint(x: l, y: t + radius))
        path.appendArc(withCenter: NSPoint(x: l + radius, y: t + radius), radius: radius, startAngle: 180, endAngle: 270)
        path.close()
        return path
    }
}
