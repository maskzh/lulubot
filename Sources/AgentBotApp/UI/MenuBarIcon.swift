import AppKit
import AgentBotCore

/// 菜单栏图标：鹿鹿侧脸剪影（轮廓与头像、应用图标同源，见 FawnFacePainter）的单色模板图，眼睛镂空，自动适配浅色 / 深色菜单栏
enum MenuBarIcon {
    /// 空闲
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：右下角加活跃圆点
    static let active = make(hasActivityBadge: true)

    /// 画布边长（pt）
    private static let canvas: CGFloat = 18
    /// 剪影可见部分的上下边距（pt）
    private static let verticalInset: CGFloat = 1
    /// 侧脸轮廓在单位坐标中的可见范围：顶部为耳尖，底部在颈部处截断；左右为耳尖到鼻尖
    private static let silhouetteTop: CGFloat = 0.17
    private static let silhouetteBottom: CGFloat = 1
    private static let silhouetteLeft: CGFloat = 0.19
    private static let silhouetteRight: CGFloat = 0.93
    /// 活跃圆点直径（pt）
    private static let badgeSize: CGFloat = 4

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // 让剪影可见部分刚好占满画布高度并水平居中
            let unit = (canvas - verticalInset * 2) / (silhouetteBottom - silhouetteTop)
            let rect = CGRect(
                x: (canvas - (silhouetteRight - silhouetteLeft) * unit) / 2 - silhouetteLeft * unit,
                y: verticalInset - silhouetteTop * unit,
                width: unit,
                height: unit
            )
            ctx.clip(to: CGRect(x: 0, y: 0, width: canvas, height: canvas - verticalInset))
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(FawnFacePainter.earPath(in: rect))
            ctx.addPath(FawnFacePainter.headPath(in: rect))
            ctx.fillPath()

            ctx.setBlendMode(.clear)
            ctx.fillEllipse(in: FawnFacePainter.unitRect(FawnFacePainter.eye, in: rect))
            ctx.setBlendMode(.normal)

            if hasActivityBadge {
                ctx.fillEllipse(in: CGRect(x: canvas - badgeSize, y: canvas - verticalInset - badgeSize, width: badgeSize, height: badgeSize))
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }
}
