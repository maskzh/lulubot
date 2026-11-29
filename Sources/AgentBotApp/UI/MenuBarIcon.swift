import AppKit
import AgentBotCore

/// 菜单栏图标：鹿鹿完整角色（圆脸、耳朵、鹿角，图形定义见 FawnFacePainter）的单色模板剪影，
/// 奶白脸斑镂空、眼睛与鼻头实心，与 App 内鹿鹿头像同一张四分之三侧脸；
/// 自动适配浅色 / 深色菜单栏
enum MenuBarIcon {
    /// 空闲
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：右下角加活跃圆点
    static let active = make(hasActivityBadge: true)

    /// 画布边长（pt）
    private static let canvas: CGFloat = 18
    /// 剪影上下边距（pt）
    private static let verticalInset: CGFloat = 1
    /// 脸斑镂空离圆脸外沿的距离（pt），留出一圈轮廓
    private static let maskInset: CGFloat = 1.1
    /// 活跃圆点直径与其外圈镂空宽度（pt）
    private static let badgeSize: CGFloat = 5
    private static let badgeGap: CGFloat = 1.2

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            // 完整角色（圆脸 + 耳朵 + 鹿角）剪影，等比缩放到画布高度并水平居中
            let bounds = FawnFacePainter.characterBounds
            let unit = (canvas - verticalInset * 2) / bounds.height
            let rect = CGRect(
                x: (canvas - bounds.width * unit) / 2 - bounds.minX * unit,
                y: verticalInset - bounds.minY * unit,
                width: unit,
                height: unit
            )
            ctx.setFillColor(NSColor.black.cgColor)
            for part in FawnFacePainter.silhouetteParts(in: rect) {
                ctx.addPath(part)
                ctx.fillPath()
            }
            // 脸斑镂空（只在圆脸内），再画回实心的眼睛与鼻头
            ctx.saveGState()
            ctx.addPath(FawnFacePainter.headPath(in: rect.insetBy(dx: maskInset, dy: maskInset)))
            ctx.clip()
            ctx.setBlendMode(.clear)
            for part in FawnFacePainter.faceMaskParts(in: rect) { ctx.addPath(part) }
            ctx.fillPath()
            ctx.restoreGState()
            for eye in FawnFacePainter.eyeRects(in: rect) { ctx.fillEllipse(in: eye) }
            ctx.addPath(FawnFacePainter.nosePath(in: rect))
            ctx.fillPath()

            if hasActivityBadge {
                let badge = CGRect(x: canvas - badgeSize, y: canvas - badgeSize, width: badgeSize, height: badgeSize)
                ctx.setBlendMode(.clear)
                ctx.fillEllipse(in: badge.insetBy(dx: -badgeGap, dy: -badgeGap))
                ctx.setBlendMode(.normal)
                ctx.fillEllipse(in: badge)
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }
}
