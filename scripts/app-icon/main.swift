// 绘制鹿鹿应用图标（1024×1024 macOS 图标网格）：奶白圆角方形底上的鹿鹿完整角色（圆脸、耳朵、鹿角），图形定义与 App 共用 FawnFacePainter。
// 由 scripts/make-app-icon.sh 与 Sources/AgentBotApp/UI/FawnFacePainter.swift 一起编译运行
import AppKit

/// 画布边长
let canvas: CGFloat = 1024
/// 图标本体：macOS 图标网格 824×824，四周留 100
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
/// 图标本体圆角
let bodyRadius: CGFloat = 185
/// 角色占底板边长的比例
let characterScale: CGFloat = 0.8

let output = CommandLine.arguments.dropFirst().first ?? "AppBundle/AppIcon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { fatalError("创建画布失败") }
// 翻转为 y 向下，与 FawnFacePainter 坐标系一致
ctx.translateBy(x: 0, y: canvas)
ctx.scaleBy(x: 1, y: -1)

// 底板阴影，再在奶白圆角方形内画鹿鹿完整角色
let bodyPath = CGPath(roundedRect: body, cornerWidth: bodyRadius, cornerHeight: bodyRadius, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: CGColor(gray: 0, alpha: 0.28))
ctx.addPath(bodyPath)
ctx.setFillColor(FawnFacePainter.background)
ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(bodyPath)
ctx.clip()
// 完整角色（鹿角、耳朵、圆脸）等比缩放到底板内居中
let bounds = FawnFacePainter.characterBounds
let unit = body.width * characterScale / max(bounds.width, bounds.height)
let characterRect = CGRect(
    x: body.midX - (bounds.midX) * unit,
    y: body.midY - (bounds.midY) * unit,
    width: unit,
    height: unit
)
FawnFacePainter.drawCharacter(in: ctx, rect: characterRect)
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("渲染图标失败")
}
try png.write(to: URL(fileURLWithPath: output))
print("已生成 \(output)")
