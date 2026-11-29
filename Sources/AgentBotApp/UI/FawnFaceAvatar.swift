import AppKit
import SwiftUI

/// 鹿鹿的默认头像：铺满圆形的小鹿脸（焦糖毛色、奶白口鼻、大眼睛、额头斑点），配色与应用图标同源。
/// 以头像外接正方形为坐标系（0~1），由外层裁成圆形
struct FawnFaceAvatar: View {
    /// 毛色渐变（上浅下深）
    private static let furTop = Color(red: 0.87, green: 0.62, blue: 0.38)
    private static let furBottom = Color(red: 0.69, green: 0.42, blue: 0.19)
    /// 耳朵外侧与内侧
    private static let ear = Color(red: 0.6, green: 0.35, blue: 0.16)
    private static let earInner = Color(red: 0.96, green: 0.77, blue: 0.68)
    /// 口鼻与斑点的奶白色
    private static let cream = Color(red: 1.0, green: 0.95, blue: 0.88)
    /// 眼睛与鼻头
    private static let dark = Color(red: 0.23, green: 0.14, blue: 0.09)
    /// 腮红
    private static let blush = Color(red: 0.95, green: 0.6, blue: 0.52).opacity(0.55)

    var body: some View {
        Canvas { context, size in
            let s = size.width
            func rect(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
                CGRect(x: (cx - w / 2) * s, y: (cy - h / 2) * s, width: w * s, height: h * s)
            }
            func oval(_ cx: CGFloat, _ cy: CGFloat, _ w: CGFloat, _ h: CGFloat) -> Path {
                Path(ellipseIn: rect(cx, cy, w, h))
            }

            // 毛色底
            context.fill(
                Path(CGRect(x: 0, y: 0, width: s, height: s)),
                with: .linearGradient(Gradient(colors: [Self.furTop, Self.furBottom]), startPoint: .zero, endPoint: CGPoint(x: 0, y: s))
            )

            // 两侧耳朵：尖叶形，从脸颊上方斜伸出圆外
            func leaf(_ length: CGFloat, _ width: CGFloat) -> Path {
                var path = Path()
                path.move(to: CGPoint(x: -length / 2 * s, y: 0))
                path.addQuadCurve(to: CGPoint(x: length / 2 * s, y: 0), control: CGPoint(x: 0, y: -width * s))
                path.addQuadCurve(to: CGPoint(x: -length / 2 * s, y: 0), control: CGPoint(x: 0, y: width * s))
                return path
            }
            for mirrored in [false, true] {
                var ear = context
                ear.translateBy(x: (mirrored ? 0.88 : 0.12) * s, y: 0.3 * s)
                ear.rotate(by: .degrees(mirrored ? 28 : -28))
                ear.fill(leaf(0.4, 0.16), with: .color(Self.ear))
                ear.fill(leaf(0.28, 0.09), with: .color(Self.earInner))
            }

            // 额头梅花鹿斑点
            for (x, y, d) in [(0.5, 0.17, 0.075), (0.4, 0.23, 0.05), (0.6, 0.23, 0.05)] {
                context.fill(oval(x, y, d, d), with: .color(Self.cream.opacity(0.85)))
            }

            // 奶白口鼻
            context.fill(oval(0.5, 0.77, 0.52, 0.4), with: .color(Self.cream))

            // 腮红
            for x in [0.18, 0.82] {
                context.fill(oval(x, 0.63, 0.14, 0.07), with: .color(Self.blush))
            }

            // 大眼睛 + 高光
            for x in [0.33, 0.67] {
                context.fill(Path(roundedRect: rect(x, 0.47, 0.12, 0.18), cornerRadius: 0.06 * s), with: .color(Self.dark))
                context.fill(oval(x - 0.015, 0.425, 0.05, 0.05), with: .color(.white.opacity(0.92)))
            }

            // 鼻头与小嘴
            context.fill(Path(roundedRect: rect(0.5, 0.645, 0.15, 0.09), cornerRadius: 0.045 * s), with: .color(Self.dark))
            var mouth = Path()
            mouth.move(to: CGPoint(x: 0.5 * s, y: 0.69 * s))
            mouth.addLine(to: CGPoint(x: 0.5 * s, y: 0.75 * s))
            mouth.move(to: CGPoint(x: 0.43 * s, y: 0.75 * s))
            mouth.addQuadCurve(to: CGPoint(x: 0.5 * s, y: 0.75 * s), control: CGPoint(x: 0.465 * s, y: 0.79 * s))
            mouth.addQuadCurve(to: CGPoint(x: 0.57 * s, y: 0.75 * s), control: CGPoint(x: 0.535 * s, y: 0.79 * s))
            context.stroke(mouth, with: .color(Self.dark), style: StrokeStyle(lineWidth: 0.022 * s, lineCap: .round, lineJoin: .round))
        }
        .aspectRatio(1, contentMode: .fit)
    }

    /// 头像图片边长（像素）
    private static let renderSize: CGFloat = 512

    /// 渲染成 PNG 数据，写入头像目录作为普通图片头像
    @MainActor
    static func pngData() -> Data? {
        let renderer = ImageRenderer(content: FawnFaceAvatar().frame(width: renderSize, height: renderSize))
        guard let cgImage = renderer.cgImage else { return nil }
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }
}
