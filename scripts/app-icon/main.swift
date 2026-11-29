// 绘制鹿鹿应用图标（1024×1024 macOS 图标网格）：奶白圆角底 + 鹿鹿头像与鹿角，图形定义与 App 共用 FawnFacePainter。
// 由 scripts/make-app-icon.sh 与 Sources/AgentBotApp/UI/FawnFacePainter.swift 一起编译运行
import AppKit

/// 画布边长
let canvas: CGFloat = 1024
/// 图标本体：macOS 图标网格 824×824，四周留 100
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
/// 图标本体圆角
let bodyRadius: CGFloat = 185
/// 鹿鹿头像直径
let faceSize: CGFloat = 500
/// 底板奶白渐变（上浅下深）
let backgroundTop = CGColor(srgbRed: 1.0, green: 0.98, blue: 0.94, alpha: 1)
let backgroundBottom = CGColor(srgbRed: 0.96, green: 0.9, blue: 0.81, alpha: 1)

let output = CommandLine.arguments.dropFirst().first ?? "AppBundle/AppIcon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { fatalError("创建画布失败") }
// 翻转为 y 向下，与 FawnFacePainter 坐标系一致
ctx.translateBy(x: 0, y: canvas)
ctx.scaleBy(x: 1, y: -1)

// 1. 底板：带投影的奶白圆角方形
let bodyPath = CGPath(roundedRect: body, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.28))
ctx.addPath(bodyPath)
ctx.setFillColor(backgroundBottom)
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
let backgroundGradient = CGGradient(colorsSpace: space, colors: [backgroundTop, backgroundBottom] as CFArray, locations: nil)!
ctx.drawLinearGradient(backgroundGradient, start: CGPoint(x: 0, y: body.minY), end: CGPoint(x: 0, y: body.maxY), options: [])

// 2. 鹿鹿头像与鹿角：整体在底板内垂直居中
let rise = faceSize * (FawnFacePainter.antlerTipHeight + FawnFacePainter.antlerStrokeRatio / 2)
let faceRect = CGRect(x: (canvas - faceSize) / 2, y: (canvas - faceSize - rise) / 2 + rise, width: faceSize, height: faceSize)
FawnFacePainter.drawAntlers(in: ctx, rect: faceRect)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: CGColor(srgbRed: 0.35, green: 0.19, blue: 0.08, alpha: 0.3))
ctx.setFillColor(FawnFacePainter.furBottom)
ctx.fillEllipse(in: faceRect)
ctx.restoreGState()
ctx.saveGState()
ctx.addEllipse(in: faceRect)
ctx.clip()
FawnFacePainter.drawFace(in: ctx, rect: faceRect)
ctx.restoreGState()
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("渲染图标失败")
}
try png.write(to: URL(fileURLWithPath: output))
print("已生成 \(output)")
