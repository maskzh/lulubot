#!/usr/bin/env swift
// 绘制鹿鹿应用图标（1024×1024 macOS 图标网格）到 AppBundle/AppIcon.png，之后运行 scripts/make-app-icon.sh 生成 icns
// 用法：swift scripts/draw-app-icon.swift [输出路径]
import AppKit

/// 画布边长
let canvas: CGFloat = 1024
/// 图标本体：macOS 图标网格 824×824，四周留 100
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
/// 图标本体圆角
let bodyRadius: CGFloat = 185

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

/// 品牌色板：鹿皮的浅驼色到焦糖色
enum Palette {
    static let backgroundTop = rgb(0xE9B983)
    static let backgroundBottom = rgb(0xB46E35)
    static let antlerTop = rgb(0x8F5A33)
    static let antlerBottom = rgb(0x6B3D1E)
    static let bubbleTop = rgb(0xFFFCF6)
    static let bubbleBottom = rgb(0xF5E6D2)
    static let eye = rgb(0x3A2416)
    static let nose = rgb(0xE27A5E)
    static let blush = rgb(0xF2A48C, 0.45)
    static let spot = rgb(0xE9B983, 0.55)
    static let ear = rgb(0xAD6C3C)
    static let earInner = rgb(0xF4C4AE)
}

func withShadow(_ color: NSColor, blur: CGFloat, offsetY: CGFloat, _ draw: () -> Void) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color
    shadow.shadowBlurRadius = blur
    // 画布已翻转（y 向下），阴影偏移需取反才会落在下方
    shadow.shadowOffset = NSSize(width: 0, height: -offsetY)
    shadow.set()
    draw()
    NSGraphicsContext.restoreGraphicsState()
}

func antlerPath(mirrored: Bool) -> NSBezierPath {
    func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: mirrored ? canvas - x : x, y: y) }
    let path = NSBezierPath()
    path.lineWidth = 46
    path.lineCapStyle = .round
    path.lineJoinStyle = .round
    // 主干：从气泡顶部向外上方伸展
    path.move(to: p(420, 420))
    path.curve(to: p(318, 228), controlPoint1: p(392, 340), controlPoint2: p(338, 290))
    // 内侧分叉
    path.move(to: p(372, 318))
    path.curve(to: p(430, 238), controlPoint1: p(400, 296), controlPoint2: p(424, 268))
    return path
}

func bubblePath() -> NSBezierPath {
    let path = NSBezierPath(ovalIn: NSRect(x: 252, y: 360, width: 520, height: 430))
    // 左下角弯弯小尾巴
    let tail = NSBezierPath()
    tail.move(to: NSPoint(x: 322, y: 660))
    tail.curve(to: NSPoint(x: 282, y: 818), controlPoint1: NSPoint(x: 330, y: 740), controlPoint2: NSPoint(x: 306, y: 792))
    tail.curve(to: NSPoint(x: 452, y: 760), controlPoint1: NSPoint(x: 346, y: 818), controlPoint2: NSPoint(x: 410, y: 796))
    tail.close()
    // 尾巴与椭圆同向绕行，合并后不会被挖空
    path.append(tail.reversed)
    return path
}

let image = NSImage(size: NSSize(width: canvas, height: canvas), flipped: true) { _ in
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: bodyRadius, yRadius: bodyRadius)

    // 1. 底板：浅驼到焦糖的竖向渐变 + 左上柔光
    withShadow(NSColor.black.withAlphaComponent(0.28), blur: 24, offsetY: 10) {
        Palette.backgroundBottom.setFill()
        bodyPath.fill()
    }
    NSGradient(starting: Palette.backgroundTop, ending: Palette.backgroundBottom)?.draw(in: bodyPath, angle: 90)
    NSGraphicsContext.saveGraphicsState()
    bodyPath.addClip()
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0)])?
        .draw(fromCenter: NSPoint(x: 330, y: 230), radius: 0, toCenter: NSPoint(x: 330, y: 230), radius: 560, options: [])
    NSGraphicsContext.restoreGraphicsState()

    // 2. 鹿角：画在气泡后面，根部被气泡盖住
    for mirrored in [false, true] {
        let antler = antlerPath(mirrored: mirrored)
        withShadow(rgb(0x5A3014, 0.35), blur: 16, offsetY: 8) {
            Palette.antlerBottom.setStroke()
            antler.stroke()
        }
        // 用描边轮廓做渐变填充
        let outline = antler.cgPath.copy(strokingWithWidth: antler.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
        let ctx = NSGraphicsContext.current!.cgContext
        ctx.saveGState()
        ctx.addPath(outline)
        ctx.clip()
        NSGradient(starting: Palette.antlerTop, ending: Palette.antlerBottom)?.draw(in: NSRect(x: 0, y: 180, width: canvas, height: 260), angle: 90)
        ctx.restoreGState()
    }

    // 耳朵：斜向外的叶形，画在气泡后面
    for mirrored in [false, true] {
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: mirrored ? canvas - 286 : 286, yBy: 452)
        transform.rotate(byDegrees: mirrored ? 28 : -28)
        transform.concat()
        withShadow(rgb(0x5A3014, 0.25), blur: 12, offsetY: 6) {
            Palette.ear.setFill()
            NSBezierPath(ovalIn: NSRect(x: -84, y: -40, width: 168, height: 80)).fill()
        }
        Palette.earInner.setFill()
        NSBezierPath(ovalIn: NSRect(x: -60, y: -22, width: 120, height: 44)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    // 3. 奶白色聊天气泡
    let bubble = bubblePath()
    withShadow(rgb(0x5A3014, 0.32), blur: 36, offsetY: 18) {
        Palette.bubbleBottom.setFill()
        bubble.fill()
    }
    NSGradient(starting: Palette.bubbleTop, ending: Palette.bubbleBottom)?.draw(in: bubble, angle: 90)

    // 额头几点梅花鹿斑点
    Palette.spot.setFill()
    for (x, y, r) in [(512.0, 418.0, 15.0), (468.0, 440.0, 11.0), (556.0, 440.0, 11.0)] {
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: r * 2, height: r * 2)).fill()
    }

    // 4. 豆豆眼（带高光）、腮红与小鼻头
    for cx in [428.0, 596.0] {
        let eye = NSRect(x: cx - 27, y: 498, width: 54, height: 96)
        Palette.eye.setFill()
        NSBezierPath(roundedRect: eye, xRadius: 27, yRadius: 27).fill()
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(ovalIn: NSRect(x: cx - 12, y: 512, width: 18, height: 18)).fill()
    }
    Palette.blush.setFill()
    for cx in [372.0, 652.0] {
        NSBezierPath(ovalIn: NSRect(x: cx - 38, y: 612, width: 76, height: 36)).fill()
    }
    Palette.nose.setFill()
    NSBezierPath(ovalIn: NSRect(x: 490, y: 604, width: 44, height: 32)).fill()
    return true
}

let output = CommandLine.arguments.dropFirst().first ?? "AppBundle/AppIcon.png"
guard let tiff = image.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fatalError("渲染图标失败")
}
try png.write(to: URL(fileURLWithPath: output))
print("已生成 \(output)")
