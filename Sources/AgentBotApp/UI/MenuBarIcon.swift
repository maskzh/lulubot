import AppKit
import AgentBotCore

/// 菜单栏图标：鹿鹿大脸（构图与头像、应用图标同源，见 FawnFacePainter）的单色模板图——圆形剪影，
/// 镂空斑点、眼睛与口鼻，口鼻内保留鼻头；自动适配浅色 / 深色菜单栏
enum MenuBarIcon {
    /// 空闲
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：右下角加活跃圆点
    static let active = make(hasActivityBadge: true)

    /// 画布边长（pt）
    private static let canvas: CGFloat = 18
    /// 圆形剪影直径（pt）
    private static let faceSize: CGFloat = 16
    /// 活跃圆点直径与其外圈镂空宽度（pt）
    private static let badgeSize: CGFloat = 5
    private static let badgeGap: CGFloat = 1.2

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let inset = (canvas - faceSize) / 2
            let rect = CGRect(x: inset, y: inset, width: faceSize, height: faceSize)
            ctx.setFillColor(NSColor.black.cgColor)
            ctx.fillEllipse(in: rect)

            // 镂空五官：斑点、眼睛、口鼻（口鼻超出圆的部分自然落在圆外）
            ctx.saveGState()
            ctx.addEllipse(in: rect)
            ctx.clip()
            ctx.setBlendMode(.clear)
            FawnFacePainter.inFaceSpace(ctx, rect: rect) { s in
                for spot in FawnFacePainter.spotRects(s) { ctx.fillEllipse(in: spot) }
                ctx.addPath(FawnFacePainter.eyePaths(s))
                ctx.fillPath()
                ctx.fillEllipse(in: FawnFacePainter.scaled(FawnFacePainter.muzzle, s))
            }
            ctx.setBlendMode(.normal)
            FawnFacePainter.inFaceSpace(ctx, rect: rect) { s in
                ctx.addPath(FawnFacePainter.nosePath(s))
                ctx.fillPath()
            }
            ctx.restoreGState()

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
