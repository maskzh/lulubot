import AppKit
import AgentBotCore

/// 菜单栏图标：卡通「长鹿角的聊天气泡」（鹿鹿 / Lulu）模板图，与主应用图标保持同一视觉语言，自动适配 macOS 浅色/深色菜单栏
enum MenuBarIcon {
    /// 空闲：长鹿角的圆润聊天气泡（镂空豆豆眼）
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：鹿角聊天气泡 + 右下角活跃圆点
    static let active = make(hasActivityBadge: true)

    private static let canvas: CGFloat = 18

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            NSColor.black.set()

            // 1. 气泡顶部生长的一对圆润卡通鹿角（主干外展 + 一对圆头内侧分叉）
            let antlers = NSBezierPath()
            antlers.lineWidth = 1.65
            antlers.lineCapStyle = .round
            antlers.lineJoinStyle = .round

            // 左鹿角主干
            antlers.move(to: NSPoint(x: 6.3, y: 6.7))
            antlers.curve(
                to: NSPoint(x: 3.4, y: 2.1),
                controlPoint1: NSPoint(x: 5.1, y: 5.1),
                controlPoint2: NSPoint(x: 4.0, y: 3.7)
            )
            // 左鹿角内侧小叉
            antlers.move(to: NSPoint(x: 4.8, y: 4.6))
            antlers.curve(
                to: NSPoint(x: 6.2, y: 2.8),
                controlPoint1: NSPoint(x: 5.4, y: 4.1),
                controlPoint2: NSPoint(x: 5.9, y: 3.5)
            )

            // 右鹿角主干
            antlers.move(to: NSPoint(x: 11.7, y: 6.7))
            antlers.curve(
                to: NSPoint(x: 14.6, y: 2.1),
                controlPoint1: NSPoint(x: 12.9, y: 5.1),
                controlPoint2: NSPoint(x: 14.0, y: 3.7)
            )
            // 右鹿角内侧小叉
            antlers.move(to: NSPoint(x: 13.2, y: 4.6))
            antlers.curve(
                to: NSPoint(x: 11.8, y: 2.8),
                controlPoint1: NSPoint(x: 12.6, y: 4.1),
                controlPoint2: NSPoint(x: 12.1, y: 3.5)
            )
            antlers.stroke()

            // 2. 圆润饱满的聊天气泡主体 + 左下角弯弯小尾巴
            let bubbleRect = NSRect(x: 2.8, y: 5.7, width: 12.4, height: 9.2)
            NSBezierPath(roundedRect: bubbleRect, xRadius: 4.6, yRadius: 4.6).fill()
            bubbleTailPath().fill()

            // 3. 运行中状态指示点（位于右下角空白处，与左下气泡尾视觉平衡且不干扰鹿角轮廓）
            if hasActivityBadge {
                NSBezierPath(ovalIn: NSRect(x: 14.2, y: 13.5, width: 3.0, height: 3.0)).fill()
            }

            // 4. 实心气泡内镂空一对萌态豆豆眼 + 精致小鼻头，与主应用 Logo 高度统一
            NSGraphicsContext.current?.compositingOperation = .clear
            let eyeW: CGFloat = 1.75
            let eyeH: CGFloat = 2.65
            let eyeY: CGFloat = 8.95
            for cx in [6.8, 11.2] {
                let rect = NSRect(x: cx - eyeW / 2, y: eyeY, width: eyeW, height: eyeH)
                NSBezierPath(roundedRect: rect, xRadius: eyeW / 2, yRadius: eyeW / 2).fill()
            }
            NSBezierPath(ovalIn: NSRect(x: 8.35, y: 11.25, width: 1.3, height: 0.95)).fill()

            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }

    private static func bubbleTailPath() -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: 4.5, y: 13.2))
        path.curve(
            to: NSPoint(x: 3.2, y: 16.4),
            controlPoint1: NSPoint(x: 4.7, y: 14.8),
            controlPoint2: NSPoint(x: 3.8, y: 15.8)
        )
        path.curve(
            to: NSPoint(x: 7.9, y: 14.6),
            controlPoint1: NSPoint(x: 4.8, y: 16.5),
            controlPoint2: NSPoint(x: 6.6, y: 15.6)
        )
        path.close()
        return path
    }
}
