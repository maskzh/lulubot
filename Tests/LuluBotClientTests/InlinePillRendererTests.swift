#if os(macOS)
import AppKit
import CoreText
import LuluBotCore
@testable import LuluBotDesign
import Testing

@Suite("内联微胶囊共用绘制器：度量与配色")
struct InlinePillRendererTests {
    /// 固定图标尺寸，让度量断言不依赖 SF Symbol 版本
    private static let iconSize = CGSize(width: 10, height: 9)
    /// 远超最大宽度的标题
    private static let longTitle = String(repeating: "很长的标题 long title ", count: 20)

    private func font(_ size: CGFloat) -> CTFont {
        NSFont.systemFont(ofSize: size)
    }

    private func titleWidth(_ title: String, _ font: CTFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: title, attributes: [.font: font]))
        return ceil(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    @Test("高度取正文行高与最小高度的较大值")
    func height() {
        let small = font(8)
        let large = font(30)
        let pill = font(11)
        #expect(InlinePillRenderer.metrics(title: "a", iconSize: Self.iconSize, bodyFont: small, pillFont: pill).size.height
            == InlinePillRenderer.minHeight)
        let expected = ceil(CTFontGetAscent(large) + CTFontGetDescent(large) + CTFontGetLeading(large))
        #expect(expected > InlinePillRenderer.minHeight)
        #expect(InlinePillRenderer.metrics(title: "a", iconSize: Self.iconSize, bodyFont: large, pillFont: pill).size.height == expected)
    }

    @Test("基线偏移让胶囊相对正文字面垂直居中", arguments: [CGFloat(8), 13, 30])
    func baseline(bodySize: CGFloat) {
        let body = font(bodySize)
        let m = InlinePillRenderer.metrics(title: "a", iconSize: Self.iconSize, bodyFont: body, pillFont: font(11))
        let ascent = CTFontGetAscent(body)
        let descent = CTFontGetDescent(body)
        // 胶囊中线与字面（上升到下降）的中线重合
        let pillMid = m.baselineOffset + m.size.height / 2
        #expect(abs(pillMid - (ascent - descent) / 2) < 0.0001)
        #expect(m.baselineOffset <= -descent)
    }

    @Test("宽度 = 外留白 + 内边距 + 图标 + 间距 + 标题（含余量）")
    func width() {
        let pill = font(11)
        let m = InlinePillRenderer.metrics(title: "README.md", iconSize: Self.iconSize, bodyFont: font(13), pillFont: pill)
        let title = titleWidth("README.md", pill) + InlinePillRenderer.titleWidthBuffer
        #expect(m.titleWidth == title)
        #expect(!m.isTruncated)
        #expect(m.size.width == InlinePillRenderer.outerGap * 2 + InlinePillRenderer.horizontalPadding * 2
            + Self.iconSize.width + InlinePillRenderer.iconTitleGap + title)
        // 标签与相邻文字只留 2pt 外留白（输入框与气泡共用）
        #expect(InlinePillRenderer.outerGap == 2)
    }

    @Test("标题超过最大宽度时封顶并标记截断")
    func truncation() {
        let pill = font(11)
        let long = InlinePillRenderer.metrics(title: Self.longTitle, iconSize: Self.iconSize, bodyFont: font(13), pillFont: pill)
        let short = InlinePillRenderer.metrics(title: "ab", iconSize: Self.iconSize, bodyFont: font(13), pillFont: pill)
        #expect(long.isTruncated)
        #expect(long.titleWidth == InlinePillRenderer.maxTitleWidth)
        #expect(long.size.width - short.size.width == InlinePillRenderer.maxTitleWidth - short.titleWidth)
        #expect(long.size.height == short.size.height)
    }

    @Test("胶囊端头是正圆弧：斜 45° 方向上距圆心半径以内在路径内、以外在路径外")
    func capsuleEndsAreCircular() {
        let rect = CGRect(x: 2, y: 0.5, width: 80, height: 18)
        let path = InlinePillRenderer.capsulePath(rect)
        let r = rect.height / 2
        let center = CGPoint(x: rect.minX + r, y: rect.midY)
        let diagonal = CGFloat(2).squareRoot() / 2
        func point(_ distance: CGFloat) -> CGPoint {
            CGPoint(x: center.x - distance * diagonal, y: center.y - distance * diagonal)
        }
        #expect(path.contains(point(r * 0.98)))
        #expect(!path.contains(point(r * 1.02)))
    }

    @Test("输入框配色按 tone 与明暗取 DS.SemanticColor")
    func composerColors() {
        for kind in [InlineToken.Kind.bot, .skill, .file] {
            let s = DS.SemanticColor.spec(for: kind)
            let light = InlinePillStyle.composer.colors(for: kind, isDark: false)
            let dark = InlinePillStyle.composer.colors(for: kind, isDark: true)
            #expect(light == InlinePillColors(text: s.lightText, icon: s.lightIcon, background: s.lightBackground, border: s.lightBorder))
            #expect(dark == InlinePillColors(text: s.darkText, icon: s.darkIcon, background: s.darkBackground, border: s.darkBorder))
            // 输入框没有悬停态
            #expect(InlinePillStyle.composer.colors(for: kind, isDark: false, isHovering: true) == light)
        }
    }

    @Test("品牌色气泡配色：白色前景，底 0.15（悬停 0.22），描边 0.32，不分 tone 与明暗")
    func onAccentColors() {
        let white = DS.InlineTokenRGBA(1, 1, 1, 1)
        let expected = InlinePillColors(
            text: white, icon: white,
            background: DS.InlineTokenRGBA(1, 1, 1, 0.15),
            border: DS.InlineTokenRGBA(1, 1, 1, 0.32)
        )
        for kind in [InlineToken.Kind.bot, .skill, .file] {
            #expect(InlinePillStyle.onAccent.colors(for: kind, isDark: false) == expected)
            #expect(InlinePillStyle.onAccent.colors(for: kind, isDark: true) == expected)
            #expect(InlinePillStyle.onAccent.colors(for: kind, isDark: false, isHovering: true).background
                == DS.InlineTokenRGBA(1, 1, 1, 0.22))
        }
    }

    @Test("绘制使用传入配色：品牌色样式的空白底按 0.15 白色填充")
    func drawUsesColors() throws {
        let token = InlineToken(kind: .file, title: "a", symbol: "doc")
        let body = font(13)
        let pill = font(11)
        let m = InlinePillRenderer.metrics(token: token, bodyFont: body, pillFont: pill)
        let w = Int(ceil(m.size.width)), h = Int(ceil(m.size.height))
        let ctx = try #require(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        InlinePillRenderer.draw(token: token, in: ctx, rect: CGRect(origin: .zero, size: m.size), pillFont: pill,
                                colors: InlinePillStyle.onAccent.colors(for: token.kind, isDark: false))
        let data = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        // 右侧内边距区域的中线：只有胶囊底色，没有图标与文字
        let x = w - Int(InlinePillRenderer.outerGap + InlinePillRenderer.horizontalPadding / 2) - 1
        let y = h / 2
        let alpha = Int(data[(y * w + x) * 4 + 3])
        #expect(abs(alpha - Int((0.15 * 255).rounded())) <= 1)
        #expect(data[(y * w + x) * 4] == data[(y * w + x) * 4 + 3])
    }
}
#endif
