import CoreGraphics

/// 鹿鹿形象的唯一图形定义：粗描边卡通小鹿（圆脸、奶白脸斑、大眼、圆润鹿角、叶形耳朵），四分之三侧脸看向右边。
/// App 内鹿鹿头像（LuluAvatar）、应用图标（scripts/app-icon）与菜单栏图标共用，只依赖 CoreGraphics。
/// 坐标系 y 向下，以圆脸外接正方形为单位（0~1）；耳朵与鹿角伸出这个正方形
enum FawnFacePainter {
    // MARK: 配色

    /// 毛色：与 BrandTheme.accent 同源的焦糖色，顶部受光更浅、右下背光更深
    static let fur = CGColor(srgbRed: 0.69, green: 0.42, blue: 0.19, alpha: 1)
    static let furLight = CGColor(srgbRed: 0.8, green: 0.53, blue: 0.28, alpha: 1)
    static let furShade = CGColor(srgbRed: 0.58, green: 0.34, blue: 0.14, alpha: 1)
    /// 脸斑、耳内与斑点的奶白色
    static let cream = CGColor(srgbRed: 0.98, green: 0.89, blue: 0.75, alpha: 1)
    /// 描边、眼睛、鼻头与嘴
    static let ink = CGColor(srgbRed: 0.24, green: 0.09, blue: 0.05, alpha: 1)
    /// 腮红
    static let blush = CGColor(srgbRed: 0.93, green: 0.49, blue: 0.39, alpha: 0.85)
    /// 眼睛高光
    static let highlight = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
    /// 头顶与角尖光泽
    static let gloss = CGColor(srgbRed: 1, green: 0.95, blue: 0.85, alpha: 0.45)
    /// 鼻头高光
    static let noseHighlight = CGColor(srgbRed: 0.85, green: 0.62, blue: 0.5, alpha: 1)
    /// 应用图标底色（奶白）
    static let background = CGColor(srgbRed: 0.99, green: 0.95, blue: 0.89, alpha: 1)

    // MARK: 尺寸（单位为圆脸直径）

    /// 描边宽度
    static let outline: CGFloat = 0.03
    /// 鹿角管径（不含描边）
    static let antlerWidth: CGFloat = 0.085
    /// 角尖中心高出圆脸顶部的距离
    static let antlerTip: CGFloat = 0.27
    /// 鹿角伸出圆脸顶部的总高度（含管径与描边），布局时据此预留空间
    static var antlerRise: CGFloat { antlerTip + antlerWidth / 2 + outline }
    /// 角尖中心超出圆脸左右边缘的距离
    static let antlerSpread: CGFloat = 0.03
    /// 整个角色（含耳朵、鹿角）在单位坐标中的范围
    static var characterBounds: CGRect { CGRect(x: -0.15, y: -antlerRise, width: 1.3, height: 1 + antlerRise) }

    // MARK: 坐标

    /// 单位坐标 → rect 内实际坐标；参考稿看向左，这里统一水平镜像为看向右
    private static func point(_ rect: CGRect) -> (CGFloat, CGFloat) -> CGPoint {
        { x, y in CGPoint(x: rect.minX + (1 - x) * rect.width, y: rect.minY + y * rect.width) }
    }

    private static func ellipse(_ rect: CGRect, _ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat, rotation: CGFloat = 0) -> CGPath {
        let p = point(rect)(cx, cy)
        var t = CGAffineTransform(translationX: p.x, y: p.y).rotated(by: -rotation * .pi / 180)
        return CGPath(ellipseIn: CGRect(x: -w * rect.width / 2, y: -h * rect.width / 2, width: w * rect.width, height: h * rect.width), transform: &t)
    }

    // MARK: 部件路径

    /// 一对鹿角的中心线（主干外展后上扬，内侧一个分叉）
    static func antlerCenterlines(in rect: CGRect) -> CGPath {
        let p = point(rect)
        let path = CGMutablePath()
        for mirrored in [false, true] {
            func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint { mirrored ? p(1 - x, y) : p(x, y) }
            path.move(to: q(0.27, 0.06))
            path.addCurve(to: q(-antlerSpread, -antlerTip), control1: q(0.12, 0.0), control2: q(-antlerSpread, -0.05))
            path.move(to: q(0.13, -0.02))
            path.addCurve(to: q(0.2, -0.2), control1: q(0.13, -0.1), control2: q(0.17, -0.17))
        }
        return path
    }

    /// 鹿角外轮廓（含描边），用于剪影
    static func antlerOutline(in rect: CGRect) -> CGPath {
        antlerCenterlines(in: rect).copy(
            strokingWithWidth: (antlerWidth + outline * 2) * rect.width,
            lineCap: .round, lineJoin: .round, miterLimit: 10
        )
    }

    /// 一只耳朵（叶形，耳根藏在脸后）；inner 为耳内浅色区域
    private static func earPath(in rect: CGRect, right: Bool, inner: Bool) -> CGPath {
        let p = point(rect)
        let (b1, tip, b2, c1, c2): (CGPoint, CGPoint, CGPoint, CGPoint, CGPoint)
        switch (right, inner) {
        case (true, false): (b1, tip, b2, c1, c2) = (p(0.8, 0.13), p(1.12, 0.1), p(0.92, 0.32), p(0.98, 0.04), p(1.06, 0.25))
        case (true, true): (b1, tip, b2, c1, c2) = (p(0.84, 0.17), p(1.06, 0.12), p(0.91, 0.27), p(0.97, 0.09), p(1.02, 0.21))
        case (false, false): (b1, tip, b2, c1, c2) = (p(0.2, 0.12), p(-0.08, 0.1), p(0.08, 0.3), p(0.02, 0.04), p(-0.05, 0.24))
        case (false, true): (b1, tip, b2, c1, c2) = (p(0.16, 0.16), p(-0.03, 0.12), p(0.09, 0.26), p(0.03, 0.09), p(-0.01, 0.2))
        }
        let path = CGMutablePath()
        path.move(to: b1)
        path.addQuadCurve(to: tip, control: c1)
        path.addQuadCurve(to: b2, control: c2)
        path.closeSubpath()
        return path
    }

    /// 圆脸
    static func headPath(in rect: CGRect) -> CGPath {
        CGPath(ellipseIn: rect, transform: nil)
    }

    /// 奶白脸斑的组成椭圆（超出圆脸的部分由调用方裁掉）
    static func faceMaskParts(in rect: CGRect) -> [CGPath] {
        [(0.44, 0.72, 0.86, 0.5), (0.185, 0.45, 0.25, 0.36), (0.61, 0.5, 0.54, 0.44)].map { (cx: CGFloat, cy: CGFloat, w: CGFloat, h: CGFloat) in
            ellipse(rect, cx, cy, w, h)
        }
    }

    /// 鼻头
    static func nosePath(in rect: CGRect) -> CGPath {
        ellipse(rect, 0.29, 0.6, 0.155, 0.115)
    }

    /// 两只眼睛（参考稿中靠近鼻子的一只略小）
    static func eyeRects(in rect: CGRect) -> [CGRect] {
        [(0.165, 0.44, 0.16), (0.605, 0.47, 0.2)].map { (cx: CGFloat, cy: CGFloat, d: CGFloat) in
            let c = point(rect)(cx, cy)
            return CGRect(x: c.x - d * rect.width / 2, y: c.y - d * rect.width / 2, width: d * rect.width, height: d * rect.width)
        }
    }

    // MARK: 绘制

    /// 画鹿角：深色描边管 → 焦糖色管体 → 角尖光泽
    static func drawAntlers(in ctx: CGContext, rect: CGRect) {
        let centerlines = antlerCenterlines(in: rect)
        ctx.saveGState()
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.addPath(centerlines)
        ctx.setStrokeColor(ink)
        ctx.setLineWidth((antlerWidth + outline * 2) * rect.width)
        ctx.strokePath()
        ctx.addPath(centerlines)
        ctx.setStrokeColor(fur)
        ctx.setLineWidth(antlerWidth * rect.width)
        ctx.strokePath()
        let p = point(rect)
        ctx.setStrokeColor(gloss)
        ctx.setLineWidth(antlerWidth * 0.28 * rect.width)
        for mirrored in [false, true] {
            func q(_ x: CGFloat, _ y: CGFloat) -> CGPoint { mirrored ? p(1 - x, y) : p(x, y) }
            ctx.move(to: q(-0.015, -0.24))
            ctx.addLine(to: q(-0.01, -0.18))
        }
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 画两只耳朵：描边 + 毛色 + 耳内奶白
    static func drawEars(in ctx: CGContext, rect: CGRect) {
        ctx.saveGState()
        ctx.setLineJoin(.round)
        for right in [false, true] {
            ctx.addPath(earPath(in: rect, right: right, inner: false))
            ctx.setFillColor(fur)
            ctx.setStrokeColor(ink)
            ctx.setLineWidth(outline * rect.width)
            ctx.drawPath(using: .fillStroke)
            ctx.addPath(earPath(in: rect, right: right, inner: true))
            ctx.setFillColor(cream)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// 在 rect（圆脸外接正方形）内画圆脸：毛色、奶白脸斑、额头斑点、眼睛、鼻头、嘴、腮红与描边。
    /// 全部落在圆内，可直接作为圆形头像
    static func drawFace(in ctx: CGContext, rect: CGRect) {
        let s = rect.width
        let p = point(rect)
        ctx.saveGState()
        ctx.addPath(headPath(in: rect))
        ctx.clip()

        // 毛色：顶部受光、右下背光
        if let gradient = CGGradient(colorsSpace: nil, colors: [furLight, fur, furShade] as CFArray, locations: [0, 0.55, 1]) {
            ctx.drawLinearGradient(gradient, start: p(0.25, 0.05), end: p(0.85, 1.0), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }

        // 奶白脸斑：双眼周围两片，往下连成口鼻
        ctx.setFillColor(cream)
        for part in faceMaskParts(in: rect) { ctx.addPath(part) }
        ctx.fillPath()

        // 额头梅花鹿斑点（椭圆，顺着头顶弧度散开）
        for (cx, cy, w, h, r) in [
            (0.29, 0.22, 0.032, 0.055, -10), (0.36, 0.155, 0.032, 0.07, 0), (0.44, 0.15, 0.032, 0.065, -15),
            (0.37, 0.28, 0.032, 0.065, 5), (0.475, 0.23, 0.035, 0.06, -45), (0.575, 0.13, 0.04, 0.07, -60)
        ] as [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] {
            ctx.addPath(ellipse(rect, cx, cy, w, h, rotation: r))
        }
        ctx.fillPath()

        // 头顶光泽
        ctx.setFillColor(gloss)
        ctx.addPath(ellipse(rect, 0.5, 0.07, 0.36, 0.05, rotation: 4))
        ctx.fillPath()

        // 腮红
        ctx.setFillColor(blush)
        ctx.addPath(ellipse(rect, 0.093, 0.625, 0.125, 0.072))
        ctx.addPath(ellipse(rect, 0.705, 0.64, 0.155, 0.078))
        ctx.fillPath()

        // 眼睛 + 两点高光（大高光在看的方向一侧上方）
        let eyes = eyeRects(in: rect)
        ctx.setFillColor(ink)
        for eye in eyes { ctx.fillEllipse(in: eye) }
        ctx.setFillColor(highlight)
        for eye in eyes {
            let d = eye.width
            ctx.fillEllipse(in: CGRect(x: eye.midX + d * 0.02, y: eye.minY + d * 0.2, width: d * 0.3, height: d * 0.3))
            ctx.fillEllipse(in: CGRect(x: eye.midX - d * 0.3, y: eye.midY + d * 0.12, width: d * 0.16, height: d * 0.16))
        }

        // 鼻头 + 高光
        ctx.setFillColor(ink)
        ctx.addPath(nosePath(in: rect))
        ctx.fillPath()
        ctx.setFillColor(noseHighlight)
        ctx.addPath(ellipse(rect, 0.28, 0.578, 0.07, 0.03))
        ctx.fillPath()

        // 「ω」形微笑
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(outline * 0.9 * s)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: p(0.3, 0.65))
        ctx.addLine(to: p(0.3, 0.69))
        ctx.move(to: p(0.19, 0.675))
        ctx.addCurve(to: p(0.3, 0.69), control1: p(0.2, 0.735), control2: p(0.28, 0.73))
        ctx.addCurve(to: p(0.45, 0.665), control1: p(0.33, 0.75), control2: p(0.43, 0.74))
        ctx.strokePath()
        ctx.restoreGState()

        // 外描边（向内收半个线宽，整体落在圆内）
        ctx.saveGState()
        ctx.setStrokeColor(ink)
        ctx.setLineWidth(outline * s)
        ctx.addPath(headPath(in: rect.insetBy(dx: outline * s / 2, dy: outline * s / 2)))
        ctx.strokePath()
        ctx.restoreGState()
    }

    /// 画完整角色：鹿角与耳朵在后，圆脸在前（应用图标）
    static func drawCharacter(in ctx: CGContext, rect: CGRect) {
        drawAntlers(in: ctx, rect: rect)
        drawEars(in: ctx, rect: rect)
        drawFace(in: ctx, rect: rect)
    }

    /// 完整角色的剪影各部件（圆脸、两只耳朵、鹿角外轮廓）。各部件绕行方向不同，需逐个填充，合并成一条路径会互相挖空
    static func silhouetteParts(in rect: CGRect) -> [CGPath] {
        [headPath(in: rect), earPath(in: rect, right: false, inner: false), earPath(in: rect, right: true, inner: false), antlerOutline(in: rect)]
    }
}
