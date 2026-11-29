// 绘制鹿鹿应用图标（1024×1024 macOS 图标网格）：圆角方形裁切的鹿鹿单色大脸与鹿角，图形定义与 App 共用 FawnFacePainter。
// 由 scripts/make-app-icon.sh 与 Sources/AgentBotApp/UI/FawnFacePainter.swift 一起编译运行
import AppKit

/// 画布边长
let canvas: CGFloat = 1024
/// 图标本体：macOS 图标网格 824×824，四周留 100
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
/// 图标本体圆角
let bodyRadius: CGFloat = 185
/// 脸部区域相对底板下移的比例（给鹿角留空间）
let faceDrop: CGFloat = 0.2

let output = CommandLine.arguments.dropFirst().first ?? "AppBundle/AppIcon.png"
let space = CGColorSpace(name: CGColorSpace.sRGB)!
guard let ctx = CGContext(
    data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
    space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { fatalError("创建画布失败") }
// 翻转为 y 向下，与 FawnFacePainter 坐标系一致
ctx.translateBy(x: 0, y: canvas)
ctx.scaleBy(x: 1, y: -1)

// 底板阴影，再在圆角方形内画鹿鹿大脸（鹿角随头一起歪、从脸顶长出）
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
// 脸部构图整体下移，给头顶的鹿角留出空间（底板已是同一奶白底色）
FawnFacePainter.drawFace(in: ctx, rect: body.offsetBy(dx: 0, dy: body.height * faceDrop), withAntlers: true)
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("渲染图标失败")
}
try png.write(to: URL(fileURLWithPath: output))
print("已生成 \(output)")
