// 绘制鹿鹿应用图标（1024×1024）：白底上的焦糖像素鹿鹿与浅焦糖斑点，图形定义与 App 共用 FawnFacePainter。
// 默认按 macOS 图标网格（圆角方形 + 阴影）；带 --ios 时铺满整张画布、不留透明边与阴影（圆角由系统裁切，透明处会被填成黑色）。
// 带 --layer 时只画斑点与鹿鹿、底透明，作前景层：macOS .icon 的白底由 icon.json 填充，暗色模式下由系统垫上与 Apple 自家图标一致的黑底。
// 由 scripts/make-app-icon.sh 与 Sources/LuluBot/UI/FawnFacePainter.swift 一起编译运行
import AppKit

/// 是否生成 iOS 图标
let isIOS = CommandLine.arguments.contains("--ios") || CommandLine.arguments.contains("--layer")
/// 是否只生成透明底的前景层（布局同 iOS 铺满）
let isLayer = CommandLine.arguments.contains("--layer")
/// 画布边长
let canvas: CGFloat = 1024
/// 图标本体：macOS 图标网格 824×824，四周留 100；iOS 铺满
let body = isIOS ? CGRect(x: 0, y: 0, width: canvas, height: canvas) : CGRect(x: 100, y: 100, width: 824, height: 824)
/// 图标本体圆角（iOS 由系统裁切）
let bodyRadius: CGFloat = isIOS ? 0 : 185
/// 鹿鹿每格边长（px）：取整数保证像素格等大，四周留出斑点带；iOS 本体更大，按约 1024/824 放大到 24
let cell: CGFloat = isIOS ? 24 : 20
/// 斑点像素边长（半格）
let spotPixel = cell / 2
/// 斑点颜色：奶白与毛色各半的浅焦糖，白底和暗色黑底上都看得清（纯奶白在白底上太淡）
let spotColor = CGColor(srgbRed: 0.835, green: 0.655, blue: 0.47, alpha: 1)
/// 斑点形状：去角的竖椭圆，两种尺寸（4×4、4×5 个斑点像素）
let spotShapes = [[".XX.", "XXXX", "XXXX", ".XX."], [".XX.", "XXXX", "XXXX", "XXXX", ".XX."]]
/// 斑点位置：左上角相对鹿鹿网格原点的斑点像素坐标 + 是否大号。
/// 泊松盘采样选定（最小中心距一致、上下左右各 4 颗、与鹿身相距 ≥ 50px），固定下来保证每次生成一致
let spots: [(x: Int, y: Int, large: Bool)] = [
    (59, 35, false), (26, 61, false), (44, 48, true), (2, 39, false), (-10, 47, false), (2, 58, false),
    (58, 51, false), (59, 1, false), (57, 17, false), (49, 61, false), (-11, 30, true), (-9, 9, true),
    (16, -9, false), (37, -9, false), (2, -9, false), (49, -9, false),
]

let output = CommandLine.arguments.dropFirst().first { !$0.hasPrefix("--") } ?? "AppBundle/AppIcon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { fatalError("创建画布失败") }
// 翻转为 y 向下，与 FawnFacePainter 坐标系一致
ctx.translateBy(x: 0, y: canvas)
ctx.scaleBy(x: 1, y: -1)

// 底板阴影，再在白色圆角方形内画斑点与焦糖鹿鹿
let bodyPath = CGPath(roundedRect: body, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)
ctx.saveGState()
if !isIOS { ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.28)) }
if !isLayer {
    ctx.addPath(bodyPath)
    ctx.setFillColor(FawnFacePainter.white)
    ctx.fillPath()
}
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
// 鹿鹿水平按重心、垂直按外框居中，原点取整对齐像素
let origin = CGPoint(
    x: (body.midX - FawnFacePainter.centroidX * cell).rounded(),
    y: (body.midY - CGFloat(FawnFacePainter.rows) * cell / 2).rounded()
)
ctx.setShouldAntialias(false)
ctx.setFillColor(spotColor)
for spot in spots {
    for (dy, line) in spotShapes[spot.large ? 1 : 0].enumerated() {
        for (dx, ch) in line.enumerated() where ch == "X" {
            ctx.fill(CGRect(
                x: origin.x + CGFloat(spot.x + dx) * spotPixel, y: origin.y + CGFloat(spot.y + dy) * spotPixel,
                width: spotPixel, height: spotPixel
            ))
        }
    }
}
FawnFacePainter.drawCharacter(
    in: ctx,
    rect: CGRect(x: origin.x, y: origin.y, width: CGFloat(FawnFacePainter.columns) * cell, height: CGFloat(FawnFacePainter.rows) * cell)
)
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("渲染图标失败")
}
try png.write(to: URL(fileURLWithPath: output))
print("已生成 \(output)")
