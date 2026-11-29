import CoreGraphics

/// 鹿鹿形象的唯一图形定义：小鹿脸头像与头鹿鹿角。App 内头像、Lead 鹿角与应用图标（scripts/app-icon）共用，
/// 只依赖 CoreGraphics。坐标系 y 向下，以头像外接正方形为单位（0~1）
enum FawnFacePainter {
    /// 毛色（与 BrandTheme.accent 同源，上浅下深）
    static let furTop = CGColor(srgbRed: 0.84, green: 0.57, blue: 0.33, alpha: 1)
    static let furBottom = CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1)
    /// 口鼻与斑点的奶白色
    static let cream = CGColor(srgbRed: 1.0, green: 0.95, blue: 0.88, alpha: 1)
    /// 眼睛与鼻头
    static let dark = CGColor(srgbRed: 0.23, green: 0.14, blue: 0.09, alpha: 1)
    /// 鹿角（栗棕，上浅下深）
    static let antlerTop = CGColor(srgbRed: 0.56, green: 0.35, blue: 0.2, alpha: 1)
    static let antlerBottom = CGColor(srgbRed: 0.42, green: 0.24, blue: 0.12, alpha: 1)

    /// 角尖高出头像顶部的比例
    static let antlerTipHeight: CGFloat = 0.32
    /// 鹿角线宽占头像直径的比例
    static let antlerStrokeRatio: CGFloat = 0.07

    /// 在 rect 内画极简小鹿脸：焦糖毛色、额头斑点、圆眼、奶白口鼻（铺满 rect，由调用方裁成圆形）
    static func drawFace(in ctx: CGContext, rect: CGRect) {
        let s = rect.width
        func r(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
            CGRect(x: rect.minX + (cx - w / 2) * s, y: rect.minY + (cy - h / 2) * s, width: w * s, height: h * s)
        }

        ctx.saveGState()
        ctx.addRect(rect)
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: nil, colors: [furTop, furBottom] as CFArray, locations: nil) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.minY), end: CGPoint(x: rect.minX, y: rect.maxY), options: [])
        }

        // 额头三颗梅花鹿斑点
        ctx.setFillColor(cream)
        for (x, y, d) in [(0.5, 0.18, 0.08), (0.39, 0.25, 0.055), (0.61, 0.25, 0.055)] {
            ctx.fillEllipse(in: r(x, y, d, d))
        }

        // 圆眼
        ctx.setFillColor(dark)
        for x in [0.34, 0.66] {
            ctx.fillEllipse(in: r(x, 0.5, 0.11, 0.13))
        }

        // 奶白口鼻与鼻头
        ctx.setFillColor(cream)
        ctx.fillEllipse(in: r(0.5, 0.79, 0.46, 0.34))
        ctx.setFillColor(dark)
        ctx.addPath(CGPath(roundedRect: r(0.5, 0.7, 0.15, 0.09), cornerWidth: 0.045 * s, cornerHeight: 0.045 * s, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// 一对鹿角的中心线（rect 为头像外接正方形，负值伸出头像上方；按 antlerStrokeRatio 描边）
    static func antlerPath(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        for mirrored in [false, true] {
            func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: rect.minX + (mirrored ? 1 - x : x) * rect.width, y: rect.minY + y * rect.height)
            }
            // 主干：从头顶内侧向外上方弯出
            path.move(to: p(0.37, 0.1))
            path.addCurve(to: p(0.1, -antlerTipHeight), control1: p(0.3, -0.06), control2: p(0.14, -0.16))
            // 下分叉：从主干约 1/3 处伸向内上方（起点落在主干上，接口不露圆头）
            path.move(to: p(0.272, -0.051))
            path.addCurve(to: p(0.35, -0.2), control1: p(0.31, -0.1), control2: p(0.34, -0.15))
            // 上分叉：从主干约 2/3 处伸出
            path.move(to: p(0.163, -0.189))
            path.addCurve(to: p(0.23, -0.31), control1: p(0.2, -0.22), control2: p(0.22, -0.27))
        }
        return path
    }

    /// 画一对鹿角（栗棕渐变描边）
    static func drawAntlers(in ctx: CGContext, rect: CGRect) {
        let outline = antlerPath(in: rect).copy(
            strokingWithWidth: rect.width * antlerStrokeRatio,
            lineCap: .round, lineJoin: .round, miterLimit: 10
        )
        ctx.saveGState()
        ctx.addPath(outline)
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: nil, colors: [antlerTop, antlerBottom] as CFArray, locations: nil) {
            let top = rect.minY - antlerTipHeight * rect.height
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.minX, y: top),
                end: CGPoint(x: rect.minX, y: rect.minY + 0.15 * rect.height),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
        }
        ctx.restoreGState()
    }
}
