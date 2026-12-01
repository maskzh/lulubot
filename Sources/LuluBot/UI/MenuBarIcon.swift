import AppKit
import LuluBotCore

/// 菜单栏图标：鹿鹿像素网格（图形定义见 FawnFacePainter）的单色模板剪影，眼睛镂空，
/// 与 App 内鹿鹿头像同一张侧脸；@2x 一格一像素，@1x 为同一轮廓的手工 2×2 简化，自动适配浅色 / 深色菜单栏
enum MenuBarIcon {
    /// 空闲
    static let idle = make(hasActivityBadge: false)
    /// 有任务运行：右下角加活跃圆点
    static let active = make(hasActivityBadge: true)

    /// 画布边长（pt）
    private static let canvas = 18
    /// 活跃圆点边长（pt，四角各去一像素成圆点），与轮廓至少隔 1 像素
    private static let badgeSize = 4
    /// @1x 网格 13×14：主网格按 2×2 简化（列 2c、2c+1 → c），额头竖直→水平台阶→竖直吻端→斜收下颌，H 为眼睛镂空
    private static let grid1x = [
        "F...........F",
        "F.F.......F.F",
        "FFFFF...FFFFF",
        "....F...F....",
        "....FFFFF....",
        "FFFFFFFFFF...",
        "FFFFFFFFFFFF.",
        "...FFFFHHFFFF",
        "...FFFFHHFFFF",
        "...FFFFFFFFF.",
        "...FFFFFFFF..",
        ".....FFFF....",
        ".....FFFF....",
        ".....FFFF....",
    ]

    private static func make(hasActivityBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: canvas, height: canvas))
        for scale in [1, 2] {
            if let rep = bitmap(scale: scale, hasActivityBadge: hasActivityBadge) { image.addRepresentation(rep) }
        }
        image.isTemplate = true
        image.accessibilityDescription = L10n.appName
        return image
    }

    /// 按倍率逐像素画一张位图：剪影在画布内居中，眼睛（K / W / H）镂空
    private static func bitmap(scale: Int, hasActivityBadge: Bool) -> NSBitmapImageRep? {
        let side = canvas * scale
        let grid = scale == 2 ? FawnFacePainter.grid : grid1x
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let ctx = NSGraphicsContext(bitmapImageRep: rep)?.cgContext else { return nil }
        rep.size = NSSize(width: canvas, height: canvas)
        // 翻转为 y 向下，与 FawnFacePainter 坐标系一致
        ctx.translateBy(x: 0, y: CGFloat(side))
        ctx.scaleBy(x: 1, y: -1)
        let columns = grid[0].count, rows = grid.count
        let rect = CGRect(x: (side - columns) / 2, y: (side - rows) / 2, width: columns, height: rows)
        let black = NSColor.black.cgColor
        FawnFacePainter.draw(grid, in: ctx, rect: rect) { "KWH.".contains($0) ? nil : black }
        if hasActivityBadge {
            let d = badgeSize * scale, x = side - d, y = side - d
            ctx.setShouldAntialias(false)
            ctx.setFillColor(black)
            ctx.fill(CGRect(x: x + scale, y: y, width: d - 2 * scale, height: d))
            ctx.fill(CGRect(x: x, y: y + scale, width: d, height: d - 2 * scale))
        }
        return rep
    }
}
