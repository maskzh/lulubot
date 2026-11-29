import CoreGraphics

/// 鹿鹿形象的唯一图形定义：单色大脸头像与头鹿鹿角。App 内头像、Lead 鹿角、应用图标（scripts/app-icon）与菜单栏图标共用，
/// 只依赖 CoreGraphics。坐标系 y 向下，以头像外接正方形为单位（0~1）
enum FawnFacePainter {
    /// 口鼻与斑点的奶白色
    static let cream = CGColor(srgbRed: 1.0, green: 0.95, blue: 0.88, alpha: 1)
    /// 眼睛与鼻头
    static let dark = CGColor(srgbRed: 0.17, green: 0.1, blue: 0.06, alpha: 1)
    /// 鹿角（栗棕，上浅下深）
    static let antlerTop = CGColor(srgbRed: 0.56, green: 0.35, blue: 0.2, alpha: 1)
    static let antlerBottom = CGColor(srgbRed: 0.42, green: 0.24, blue: 0.12, alpha: 1)

    /// 角尖高出头像顶部的比例
    static let antlerTipHeight: CGFloat = 0.32
    /// 鹿角线宽占头像直径的比例
    static let antlerStrokeRatio: CGFloat = 0.07

    /// 大脸构图：一块焦糖色的大脸色块歪着头、被外框裁切，奶白底在左上露出负形；五官挤在右上。
    /// 脸部坐标系原点（占 rect 边长）与歪头角度
    static let faceCenter = CGPoint(x: 0.58, y: 0.62)
    static let faceTilt: CGFloat = -14
    /// 以下均在脸部坐标系中（单位为 rect 边长，原点为 faceCenter，已按 faceTilt 旋转）
    /// 脸部色块（圆角比例 0.5 即平滑椭圆，没有圆角与直边交界的折角）
    static let faceBlob = CGRect(x: -0.62, y: -0.5, width: 1.18, height: 1.2)
    static let faceBlobCornerRatio: CGFloat = 0.5
    /// 额头梅花鹿斑点：一大两小（中心与直径）
    static let foreheadSpots: [(x: CGFloat, y: CGFloat, d: CGFloat)] = [(-0.17, -0.33, 0.1), (-0.3, -0.25, 0.065), (-0.05, -0.24, 0.065)]
    /// 胶囊眼：两只眼的水平中心、共同的垂直中心与宽高
    static let eyeCenters: [CGFloat] = [0.02, 0.25]
    static let eyeY: CGFloat = -0.07
    static let eyeSize = CGSize(width: 0.13, height: 0.24)
    /// 奶白底色
    static let background = CGColor(srgbRed: 0.98, green: 0.92, blue: 0.84, alpha: 1)
    /// 脸部色块颜色（平涂品牌焦糖色）
    static let face = CGColor(srgbRed: 0.72, green: 0.44, blue: 0.2, alpha: 1)

    /// 在脸部坐标系中执行绘制（s 为 rect 边长）
    static func inFaceSpace(_ ctx: CGContext, rect: CGRect, _ draw: (CGFloat) -> Void) {
        ctx.saveGState()
        ctx.translateBy(x: rect.minX + faceCenter.x * rect.width, y: rect.minY + faceCenter.y * rect.width)
        ctx.rotate(by: faceTilt * .pi / 180)
        draw(rect.width)
        ctx.restoreGState()
    }

    static func blobPath(_ s: CGFloat) -> CGPath {
        let r = CGRect(x: faceBlob.minX * s, y: faceBlob.minY * s, width: faceBlob.width * s, height: faceBlob.height * s)
        return CGPath(roundedRect: r, cornerWidth: r.width * faceBlobCornerRatio, cornerHeight: r.height * faceBlobCornerRatio, transform: nil)
    }

    static func spotRects(_ s: CGFloat) -> [CGRect] {
        foreheadSpots.map { CGRect(x: ($0.x - $0.d / 2) * s, y: ($0.y - $0.d / 2) * s, width: $0.d * s, height: $0.d * s) }
    }

    static func eyePaths(_ s: CGFloat) -> CGPath {
        let path = CGMutablePath()
        for x in eyeCenters {
            let r = CGRect(x: (x - eyeSize.width / 2) * s, y: (eyeY - eyeSize.height / 2) * s, width: eyeSize.width * s, height: eyeSize.height * s)
            path.addRoundedRect(in: r, cornerWidth: r.width / 2, cornerHeight: r.width / 2)
        }
        return path
    }

    /// 以 rect 为构图画鹿鹿大脸（底色铺满 rect，色块超出 rect，由调用方裁成圆形或圆角方形）；withAntlers 时鹿角随头一起歪、从脸顶长出
    static func drawFace(in ctx: CGContext, rect: CGRect, withAntlers: Bool = false) {
        // 不在这里裁切：色块与鹿角会超出 rect，由调用方裁成圆形或圆角方形
        ctx.saveGState()
        ctx.setFillColor(background)
        ctx.fill(rect)
        inFaceSpace(ctx, rect: rect) { s in
            if withAntlers {
                // 鹿角外接正方形：根部落在脸部色块顶边略内侧
                let width = headAntlerWidth * s
                drawAntlers(in: ctx, rect: CGRect(
                    x: (faceBlob.midX - headAntlerWidth / 2) * s,
                    y: faceBlob.minY * s - width * headAntlerRootInset,
                    width: width,
                    height: width
                ))
            }
            ctx.setFillColor(face)
            ctx.addPath(blobPath(s))
            ctx.fillPath()
            ctx.setFillColor(cream)
            for spot in spotRects(s) { ctx.fillEllipse(in: spot) }
            ctx.setFillColor(dark)
            ctx.addPath(eyePaths(s))
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// 长在头上的鹿角外接正方形边长（占 rect 边长）与根部伸入色块的比例
    static let headAntlerWidth: CGFloat = 0.62
    static let headAntlerRootInset: CGFloat = 0.02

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
