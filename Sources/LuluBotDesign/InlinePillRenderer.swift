import CoreGraphics
import CoreText
import Foundation
import LuluBotCore
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// 内联微胶囊配色：几何与排版两处共用，只有配色随所在底色不同
public enum InlinePillStyle: Equatable, Sendable {
    /// 输入框（中性底）：按 `InlineTokenTone` 着色，区分浅色 / 深色
    case composer
    /// 已发送气泡（实心品牌色底）：统一用 `BrandTheme.onAccent` 单色，不分 tone 与明暗
    case onAccent

    /// 品牌色底上的前景色，与 `BrandTheme.onAccent`（白色）同值
    static let onAccentForeground = DS.InlineTokenRGBA(1, 1, 1, 1)
    /// 品牌色底上胶囊底色的不透明度
    static let onAccentBackgroundOpacity: CGFloat = 0.15
    /// 品牌色底上可点击胶囊悬停时底色加深后的不透明度
    static let onAccentHoverBackgroundOpacity: CGFloat = 0.22
    /// 品牌色底上胶囊描边的不透明度
    static let onAccentBorderOpacity: CGFloat = 0.32

    /// 解析为确定的 sRGB 颜色；`isHovering` 只对 `.onAccent` 生效（输入框没有悬停态）
    public func colors(for kind: InlineToken.Kind, isDark: Bool, isHovering: Bool = false) -> InlinePillColors {
        switch self {
        case .composer:
            let s = DS.SemanticColor.spec(for: kind)
            return InlinePillColors(
                text: isDark ? s.darkText : s.lightText,
                icon: isDark ? s.darkIcon : s.lightIcon,
                background: isDark ? s.darkBackground : s.lightBackground,
                border: isDark ? s.darkBorder : s.lightBorder
            )
        case .onAccent:
            let fg = Self.onAccentForeground
            let backgroundOpacity = isHovering ? Self.onAccentHoverBackgroundOpacity : Self.onAccentBackgroundOpacity
            return InlinePillColors(
                text: fg,
                icon: fg,
                background: DS.InlineTokenRGBA(fg.red, fg.green, fg.blue, fg.alpha * backgroundOpacity),
                border: DS.InlineTokenRGBA(fg.red, fg.green, fg.blue, fg.alpha * Self.onAccentBorderOpacity)
            )
        }
    }
}

/// 解析后的胶囊颜色（sRGB）
public struct InlinePillColors: Equatable, Sendable {
    public let text: DS.InlineTokenRGBA
    public let icon: DS.InlineTokenRGBA
    public let background: DS.InlineTokenRGBA
    public let border: DS.InlineTokenRGBA
}

/// 胶囊度量：尺寸含左右外留白，可直接作为文本附件的 bounds
public struct InlinePillMetrics: Equatable, Sendable {
    /// 附件整体尺寸（含左右外留白）
    public let size: CGSize
    /// 附件底边相对正文基线的偏移（负值表示在基线下方），即 NSTextAttachment bounds 的 y
    public let baselineOffset: CGFloat
    /// 标题占位宽度（已按最大宽度封顶）
    public let titleWidth: CGFloat
    /// 标题超出最大宽度、绘制时需要居中省略
    public let isTruncated: Bool
}

/// 输入框与已发送气泡共用的内联微胶囊度量与绘制：度量用 CoreText，胶囊用 CoreGraphics；
/// 字体推导、SF Symbol 图标、胶囊端头形状与标题的系统文字绘制按平台分开（见各处 `#if`）
public enum InlinePillRenderer {
    /// 胶囊左右外留白
    static let outerGap: CGFloat = DS.Control.composerInlinePillOuterGap
    /// 胶囊左右内边距
    static let horizontalPadding: CGFloat = DS.Control.composerInlinePillHorizontalPadding
    /// 图标与标题间距
    static let iconTitleGap: CGFloat = DS.Control.composerInlinePillIconGap
    /// 标题最大绘制宽度
    static let maxTitleWidth: CGFloat = DS.Control.composerInlinePillMaxTitleWidth
    /// 胶囊最小高度（与单行正文最小高度齐平，不撑高单行输入胶囊）
    static let minHeight: CGFloat = DS.Control.composerInlinePillMinHeight
    /// 图标字号相对标题字号的比例
    static let symbolScaleRatio: CGFloat = DS.Control.inlinePillIconSize / DS.Control.inlinePillFontSize
    /// 标题宽度防截断余量
    static let titleWidthBuffer: CGFloat = DS.Spacing.xxs
    /// 描边线宽
    static let borderWidth: CGFloat = DS.Stroke.hairline
    /// macOS 胶囊字号相对正文字号的缩减量
    static let macFontSizeDelta: CGFloat = DS.Spacing.xxs

    // MARK: - 度量

    /// 按正文字体、胶囊字体与图标尺寸计算度量（纯函数，不依赖平台图片）
    public static func metrics(title: String, iconSize: CGSize, bodyFont: CTFont, pillFont: CTFont) -> InlinePillMetrics {
        let ascent = CTFontGetAscent(bodyFont)
        let descent = CTFontGetDescent(bodyFont)
        let lineHeight = ascent + descent
        let height = max(minHeight, ceil(lineHeight + CTFontGetLeading(bodyFont)))

        let rawTitleWidth = ceil(titleWidth(title, font: pillFont))
        let titleWidth = min(rawTitleWidth + titleWidthBuffer, maxTitleWidth)
        let width = outerGap * 2 + horizontalPadding * 2 + ceil(iconSize.width) + iconTitleGap + titleWidth

        // 超出字面高度的部分上下均分，使胶囊相对正文垂直居中
        let overflow = max(0, height - lineHeight)
        return InlinePillMetrics(
            size: CGSize(width: width, height: height),
            baselineOffset: -descent - overflow / 2,
            titleWidth: titleWidth,
            isTruncated: rawTitleWidth > maxTitleWidth
        )
    }

    /// 按 token 的标题与图标计算度量
    public static func metrics(token: InlineToken, bodyFont: CTFont, pillFont: CTFont) -> InlinePillMetrics {
        metrics(title: token.title, iconSize: symbolSize(token.symbol, pillFont: pillFont), bodyFont: bodyFont, pillFont: pillFont)
    }

    // MARK: - 绘制

    /// 在 y 轴向下（左上角为原点）的上下文中把胶囊画进 `rect`（通常即附件 frame，含外留白）
    public static func draw(token: InlineToken, in context: CGContext, rect: CGRect, pillFont: CTFont, colors: InlinePillColors) {
        let pillRect = rect.insetBy(dx: outerGap, dy: borderWidth / 2)
        let path = capsulePath(pillRect)

        context.saveGState()
        defer { context.restoreGState() }

        context.setFlatness(curveFlatness)
        context.addPath(path)
        context.setFillColor(cgColor(colors.background))
        context.fillPath()
        context.addPath(path)
        context.setStrokeColor(cgColor(colors.border))
        context.setLineWidth(borderWidth)
        context.strokePath()

        var cursorX = pillRect.minX + horizontalPadding
        if let iconWidth = drawSymbol(token.symbol, pillFont: pillFont, color: colors.icon, in: context, leadingX: cursorX, midY: pillRect.midY) {
            cursorX += ceil(iconWidth) + iconTitleGap
        }

        // 宽度判定用 CoreText（与系统测宽一致）；绘制交给系统文字绘制，行高与基线按主字体，中文回退字体不改变位置
        let truncatedWidth: CGFloat? = ceil(titleWidth(token.title, font: pillFont)) > maxTitleWidth
            ? ceil(max(0, pillRect.maxX - horizontalPadding - cursorX))
            : nil
        drawTitle(token.title, font: pillFont, color: colors.text, in: context, x: floor(cursorX), midY: pillRect.midY, truncatedWidth: truncatedWidth)
    }

    /// 绘制标题：未超宽时整行绘制，避免中文字距微差误截断成「…」；超宽时在 `truncatedWidth` 内居中省略。
    /// 用 AppKit / UIKit 同名的 NSString 绘制，需把上下文设为当前
    private static func drawTitle(
        _ title: String,
        font: CTFont,
        color: DS.InlineTokenRGBA,
        in context: CGContext,
        x: CGFloat,
        midY: CGFloat,
        truncatedWidth: CGFloat?
    ) {
        #if canImport(AppKit)
        let foreground = NSColor(cgColor: cgColor(color)) ?? .labelColor
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        defer { NSGraphicsContext.restoreGraphicsState() }
        #elseif canImport(UIKit)
        let foreground = UIColor(cgColor: cgColor(color))
        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }
        #endif
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: foreground]
        let size = (title as NSString).size(withAttributes: attrs)
        let y = floor(midY - size.height / 2)
        guard let truncatedWidth else {
            (title as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: attrs)
            return
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingMiddle
        attrs[.paragraphStyle] = paragraph
        let rect = CGRect(x: x, y: y, width: truncatedWidth, height: ceil(size.height))
        #if canImport(AppKit)
        (title as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        #elseif canImport(UIKit)
        (title as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs, context: nil)
        #endif
    }

    /// 曲线展平精度，与 AppKit `NSBezierPath.defaultFlatness` 相同
    static let curveFlatness: CGFloat = 0.6
    /// 圆弧的贝塞尔控制点系数，与 AppKit `NSBezierPath(roundedRect:)` 相同，保证与改造前逐像素一致
    static let arcControlRatio: CGFloat = 0.55228

    /// 胶囊路径。两端改造前本就不同，此处原样保留：
    /// macOS 是正圆弧端头（与 `NSBezierPath(roundedRect:xRadius:yRadius:)` 元素一致）；
    /// iOS 是 `UIBezierPath(roundedRect:cornerRadius:)` 的连续曲率端头
    static func capsulePath(_ rect: CGRect) -> CGPath {
        #if canImport(AppKit)
        let r = rect.height / 2
        let k = r * arcControlRatio
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r),
                      control1: CGPoint(x: rect.minX + r - k, y: rect.maxY), control2: CGPoint(x: rect.minX, y: rect.maxY - r + k))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                      control1: CGPoint(x: rect.minX, y: rect.minY + r - k), control2: CGPoint(x: rect.minX + r - k, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r),
                      control1: CGPoint(x: rect.maxX - r + k, y: rect.minY), control2: CGPoint(x: rect.maxX, y: rect.minY + r - k))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                      control1: CGPoint(x: rect.maxX, y: rect.maxY - r + k), control2: CGPoint(x: rect.maxX - r + k, y: rect.maxY))
        path.closeSubpath()
        return path
        #else
        return UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).cgPath
        #endif
    }

    // MARK: - 排版

    /// 标题的排版宽度（CoreText，与系统 NSString 测宽一致）
    static func titleWidth(_ title: String, font: CTFont) -> CGFloat {
        let attrs = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: title, attributes: attrs))
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    static func cgColor(_ c: DS.InlineTokenRGBA) -> CGColor {
        CGColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: c.alpha)
    }

    // MARK: - 分平台：字体推导与 SF Symbol 图标

    #if canImport(AppKit)
    /// macOS 胶囊字体：正文字号减 2，不小于 `DS.Control.inlinePillFontSize`，中等字重
    public static func pillFont(forBody body: NSFont) -> NSFont {
        let size = max(DS.Control.inlinePillFontSize, body.pointSize - macFontSizeDelta)
        let desc = body.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.medium]
        ])
        return NSFont(descriptor: desc, size: size) ?? NSFont.systemFont(ofSize: size, weight: .medium)
    }

    private static func symbolImage(_ name: String, pillFont: CTFont) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: CTFontGetSize(pillFont) * symbolScaleRatio, weight: .semibold)
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config)
    }

    static func symbolSize(_ name: String, pillFont: CTFont) -> CGSize {
        symbolImage(name, pillFont: pillFont)?.size ?? CGSize(width: CTFontGetSize(pillFont), height: 0)
    }

    private static func drawSymbol(_ name: String, pillFont: CTFont, color: DS.InlineTokenRGBA, in context: CGContext, leadingX: CGFloat, midY: CGFloat) -> CGFloat? {
        guard let raw = symbolImage(name, pillFont: pillFont) else { return nil }
        let size = raw.size
        let tint = NSColor(cgColor: cgColor(color)) ?? .labelColor
        let tinted = NSImage(size: size, flipped: false) { rect in
            raw.draw(in: rect)
            tint.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        tinted.draw(in: CGRect(x: leadingX, y: midY - size.height / 2, width: size.width, height: size.height))
        NSGraphicsContext.restoreGraphicsState()
        return size.width
    }
    #elseif canImport(UIKit)
    /// iOS 胶囊字体：`DS.Control.inlinePillFontSize` 随 Dynamic Type 缩放，中等字重
    public static func pillFont(forBody body: UIFont, traitCollection: UITraitCollection) -> UIFont {
        let size = UIFontMetrics(forTextStyle: .body)
            .scaledValue(for: DS.Control.inlinePillFontSize, compatibleWith: traitCollection)
        let descriptor = body.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium]
        ])
        return UIFont(descriptor: descriptor, size: size)
    }

    private static func symbolImage(_ name: String, pillFont: CTFont) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: CTFontGetSize(pillFont) * symbolScaleRatio, weight: .semibold)
        return UIImage(systemName: name, withConfiguration: config)
    }

    static func symbolSize(_ name: String, pillFont: CTFont) -> CGSize {
        symbolImage(name, pillFont: pillFont)?.size ?? CGSize(width: CTFontGetSize(pillFont), height: 0)
    }

    private static func drawSymbol(_ name: String, pillFont: CTFont, color: DS.InlineTokenRGBA, in context: CGContext, leadingX: CGFloat, midY: CGFloat) -> CGFloat? {
        guard let raw = symbolImage(name, pillFont: pillFont) else { return nil }
        let image = raw.withTintColor(UIColor(cgColor: cgColor(color)), renderingMode: .alwaysOriginal)
        let size = image.size
        UIGraphicsPushContext(context)
        image.draw(in: CGRect(x: leadingX, y: midY - size.height / 2, width: size.width, height: size.height))
        UIGraphicsPopContext()
        return size.width
    }
    #endif
}
