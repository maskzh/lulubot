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

    @Test("标题上限收窄后仍容纳常规 8~10 字文件名，并能封顶极长标题")
    func maxTitleWidthBudget() {
        let pill = font(11)
        let body = font(13)
        // 常规 8~10 字中文文件名（含扩展名）应完整显示，不提前截断
        let normal = InlinePillRenderer.metrics(
            title: "设计规范说明文档.pdf",
            iconSize: Self.iconSize,
            bodyFont: body,
            pillFont: pill
        )
        #expect(!normal.isTruncated)
        // 上限收窄后，极长文件名仍被截断到上限宽度
        let long = InlinePillRenderer.metrics(title: Self.longTitle, iconSize: Self.iconSize, bodyFont: body, pillFont: pill)
        #expect(InlinePillRenderer.maxTitleWidth <= 168)
        #expect(long.isTruncated)
        #expect(long.titleWidth == InlinePillRenderer.maxTitleWidth)
        let expectedWidth = InlinePillRenderer.outerGap * 2 + InlinePillRenderer.horizontalPadding * 2
            + Self.iconSize.width + InlinePillRenderer.iconTitleGap + InlinePillRenderer.maxTitleWidth
        #expect(long.size.width == expectedWidth)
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

    /// 全部内联标签类型清单（用于校验输入框中性配色对所有类型一致）
    private static let allTokenKinds: [InlineToken.Kind] = [
        .selection, .screenshot, .file, .image, .video, .audio, .url,
        .reminders, .calendar, .notes, .shortcuts, .memory, .tool, .skill,
        .bot, .quote
    ]
    /// 浅色玻璃输入框典型参考底色亮度（sRGB 0.95 浅灰玻璃）
    private static let lightGlassBaseLuminance: CGFloat = 0.95
    /// 深色玻璃输入框典型参考底色亮度（sRGB 0.16 深灰玻璃）
    private static let darkGlassBaseLuminance: CGFloat = 0.16

    private func isNeutral(_ color: DS.InlineTokenRGBA) -> Bool {
        color.red == color.green && color.green == color.blue
    }

    private func srgbLuminance(_ channel: CGFloat) -> CGFloat {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private func contrastRatio(foreground: CGFloat, background: CGFloat) -> CGFloat {
        let l1 = srgbLuminance(foreground)
        let l2 = srgbLuminance(background)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }

    @Test("输入框配色统一为中性贴玻璃色板，不按类型上色且明暗各有对比度")
    func composerColors() {
        let s = DS.SemanticColor.composerPillSpec
        let expectedLight = InlinePillColors(
            text: s.lightText, icon: s.lightIcon,
            background: s.lightBackground, border: s.lightBorder
        )
        let expectedDark = InlinePillColors(
            text: s.darkText, icon: s.darkIcon,
            background: s.darkBackground, border: s.darkBorder
        )

        // 所有类型在浅色 / 深色下均返回完全一致的中性配色，且输入框无悬停态
        for kind in Self.allTokenKinds {
            let light = InlinePillStyle.composer.colors(for: kind, isDark: false)
            let dark = InlinePillStyle.composer.colors(for: kind, isDark: true)
            #expect(light == expectedLight)
            #expect(dark == expectedDark)
            #expect(InlinePillStyle.composer.colors(for: kind, isDark: false, isHovering: true) == light)
            #expect(InlinePillStyle.composer.colors(for: kind, isDark: true, isHovering: true) == dark)
        }

        // 浅色 / 深色全部色值保持纯中性灰阶（R == G == B），且双主题互异
        #expect(expectedLight != expectedDark)
        for color in [
            s.lightText, s.lightIcon, s.lightBackground, s.lightBorder,
            s.darkText, s.darkIcon, s.darkBackground, s.darkBorder
        ] {
            #expect(isNeutral(color))
        }

        // 浅色模式：深色主文字清晰、中性图标略柔和、半透浅灰底配极细描边
        let lightPillSurface = Self.lightGlassBaseLuminance * (1 - s.lightBackground.alpha)
            + s.lightBackground.red * s.lightBackground.alpha
        #expect(s.lightBackground.alpha > 0 && s.lightBackground.alpha < s.lightBorder.alpha)
        #expect(s.lightText.red < s.lightIcon.red)
        #expect(contrastRatio(foreground: s.lightText.red, background: lightPillSurface) >= 7.0)
        #expect(contrastRatio(foreground: s.lightIcon.red, background: lightPillSurface) >= 3.0)

        // 深色模式：浅色主文字清晰、中性图标略柔和、半透白底配柔和极细描边
        let darkPillSurface = Self.darkGlassBaseLuminance * (1 - s.darkBackground.alpha)
            + s.darkBackground.red * s.darkBackground.alpha
        #expect(s.darkBackground.alpha > 0 && s.darkBackground.alpha < s.darkBorder.alpha)
        #expect(s.darkText.red > s.darkIcon.red)
        #expect(contrastRatio(foreground: s.darkText.red, background: darkPillSurface) >= 7.0)
        #expect(contrastRatio(foreground: s.darkIcon.red, background: darkPillSurface) >= 4.5)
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
