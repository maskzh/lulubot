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

    /// 侧脸轮廓：耳朵（从后脑顶部朝后上方伸出的叶形）
    static func earPath(in rect: CGRect) -> CGPath {
        let p = unitPoint(in: rect)
        let ear = CGMutablePath()
        ear.move(to: p(0.37, 0.39))
        ear.addQuadCurve(to: p(0.19, 0.17), control: p(0.22, 0.33))
        ear.addQuadCurve(to: p(0.46, 0.33), control: p(0.38, 0.19))
        ear.closeSubpath()
        return ear
    }

    /// 侧脸轮廓：头颈（后颈 → 后脑 → 额头 → 鼻梁 → 鼻尖 → 下颌 → 前颈，颈部伸出 rect 底部）
    static func headPath(in rect: CGRect) -> CGPath {
        let p = unitPoint(in: rect)
        let head = CGMutablePath()
        head.move(to: p(0.24, 1.05))
        head.addCurve(to: p(0.38, 0.42), control1: p(0.26, 0.8), control2: p(0.3, 0.52))
        head.addCurve(to: p(0.62, 0.32), control1: p(0.44, 0.34), control2: p(0.53, 0.3))
        head.addCurve(to: p(0.88, 0.56), control1: p(0.73, 0.35), control2: p(0.82, 0.45))
        head.addCurve(to: p(0.8, 0.68), control1: p(0.93, 0.63), control2: p(0.88, 0.69))
        head.addCurve(to: p(0.6, 0.71), control1: p(0.73, 0.68), control2: p(0.66, 0.7))
        head.addCurve(to: p(0.62, 1.05), control1: p(0.56, 0.8), control2: p(0.58, 0.93))
        head.closeSubpath()
        return head
    }

    /// 眼睛与鼻尖（中心与宽高，单位坐标）
    static let eye = CGRect(x: 0.62, y: 0.46, width: 0.075, height: 0.085)
    static let nose = CGRect(x: 0.85, y: 0.585, width: 0.07, height: 0.06)
    /// 颈部梅花鹿斑点（一大两小，中心与直径，单位坐标）
    static let neckSpots: [(x: CGFloat, y: CGFloat, d: CGFloat)] = [(0.4, 0.78, 0.06), (0.48, 0.88, 0.045), (0.36, 0.92, 0.04)]

    /// 单位坐标中心与宽高 → rect 内的实际矩形
    static func unitRect(_ unit: CGRect, in rect: CGRect) -> CGRect {
        CGRect(
            x: rect.minX + (unit.minX - unit.width / 2) * rect.width,
            y: rect.minY + (unit.minY - unit.height / 2) * rect.width,
            width: unit.width * rect.width,
            height: unit.height * rect.width
        )
    }

    private static func unitPoint(in rect: CGRect) -> (CGFloat, CGFloat) -> CGPoint {
        { x, y in CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.width) }
    }

    /// 在 rect 内画鹿鹿侧脸：焦糖底上一只朝右的奶白鹿头，一只眼、一个鼻尖、颈部三颗斑点（铺满 rect，由调用方裁成圆形）
    static func drawFace(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.addRect(rect)
        ctx.clip()
        if let gradient = CGGradient(colorsSpace: nil, colors: [furTop, furBottom] as CFArray, locations: nil) {
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.minX, y: rect.minY), end: CGPoint(x: rect.minX, y: rect.maxY), options: [])
        }
        ctx.setFillColor(cream)
        ctx.addPath(earPath(in: rect))
        ctx.addPath(headPath(in: rect))
        ctx.fillPath()

        ctx.setFillColor(dark)
        ctx.fillEllipse(in: unitRect(eye, in: rect))
        ctx.fillEllipse(in: unitRect(nose, in: rect))

        ctx.setFillColor(furBottom)
        for spot in neckSpots {
            ctx.fillEllipse(in: unitRect(CGRect(x: spot.x, y: spot.y, width: spot.d, height: spot.d), in: rect))
        }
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
