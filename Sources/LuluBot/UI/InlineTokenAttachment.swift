import AppKit
import LuluBotCore
import LuluBotDesign
import Foundation

/// 输入框内的原子化微胶囊标签附件（单字符 `\u{FFFC}`：支持一次 Backspace 整块删除、原生 ⌘Z 撤销、悬停显示摘要）
final class InlineTokenAttachment: NSTextAttachment {
    let token: InlineToken

    @MainActor
    init(token: InlineToken) {
        self.token = token
        super.init(data: nil, ofType: nil)
        self.attachmentCell = InlineTokenAttachmentCell(token: token)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// 矢量绘制的原子微胶囊单元：Retina 清晰度、浅/深色与系统字体大小自适应、与正文字基线齐平零跳高
final class InlineTokenAttachmentCell: NSTextAttachmentCell {
    let token: InlineToken

    /// 胶囊左右外留白
    private nonisolated static let horizontalOuterGap: CGFloat = DS.Control.composerInlinePillOuterGap
    /// 胶囊左右内边距
    private nonisolated static let horizontalInnerPadding: CGFloat = DS.Control.composerInlinePillHorizontalPadding
    /// 胶囊图标与标题间距
    private nonisolated static let iconTitleGap: CGFloat = DS.Control.composerInlinePillIconGap
    /// 胶囊标题最大绘制宽度
    private nonisolated static let maxTitleWidth: CGFloat = DS.Control.composerInlinePillMaxTitleWidth
    /// 胶囊最小高度（与单行输入框最小文本高度对齐，提升点击面积且不撑高单行胶囊）
    private nonisolated static let minPillHeight: CGFloat = DS.Control.composerInlinePillMinHeight
    /// 图标相对胶囊标题字号的缩放系数（与已发送气泡严格同比例）
    private nonisolated static let symbolScaleRatio: CGFloat = DS.Control.inlinePillIconSize / DS.Control.inlinePillFontSize
    /// 标题绘制宽度防截断余量
    private nonisolated static let titleWidthBuffer: CGFloat = DS.Spacing.xxs
    /// 胶囊字号相对正文的缩减量
    private nonisolated static let pillFontSizeDelta: CGFloat = DS.Spacing.xxs

    init(token: InlineToken) {
        self.token = token
        super.init(textCell: token.title)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private nonisolated var bodyFont: NSFont {
        NSFont.preferredFont(forTextStyle: .body)
    }

    private nonisolated var pillFont: NSFont {
        let base = bodyFont
        let size = max(DS.Control.inlinePillFontSize, base.pointSize - Self.pillFontSizeDelta)
        let desc = base.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.medium]
        ])
        return NSFont(descriptor: desc, size: size) ?? NSFont.systemFont(ofSize: size, weight: .medium)
    }

    private nonisolated var palette: DS.SemanticColor.NSPillPalette {
        DS.SemanticColor.nsPalette(for: token.kind)
    }

    private nonisolated func symbolImage(for font: NSFont) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize * Self.symbolScaleRatio, weight: .semibold)
        return NSImage(systemSymbolName: token.symbol, accessibilityDescription: token.title)?
            .withSymbolConfiguration(config)
    }

    override func cellSize() -> NSSize {
        let base = bodyFont
        let font = pillFont
        // 与单行正文最小高度齐平，扩大视觉与点击热区且不撑高单行 36pt 输入框
        let pillHeight = max(Self.minPillHeight, ceil(base.ascender - base.descender + base.leading))

        let titleSize = (token.title as NSString).size(withAttributes: [.font: font])
        let clampedTitleWidth = min(ceil(titleSize.width) + Self.titleWidthBuffer, Self.maxTitleWidth)
        let iconWidth = ceil(symbolImage(for: font)?.size.width ?? font.pointSize)
        let pillWidth = Self.horizontalInnerPadding * 2 + iconWidth + Self.iconTitleGap + clampedTitleWidth
        return NSSize(width: pillWidth + Self.horizontalOuterGap * 2, height: pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        let base = bodyFont
        let lineHeight = base.ascender - base.descender
        let pillHeight = max(Self.minPillHeight, ceil(lineHeight + base.leading))
        // 超出字面高度的部分上下均分，使胶囊相对正文垂直居中
        let verticalOverflow = max(0, pillHeight - lineHeight)
        return NSPoint(x: 0, y: base.descender - verticalOverflow / 2)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let pillRect = cellFrame.insetBy(dx: Self.horizontalOuterGap, dy: DS.Stroke.hairline / 2)
        let radius = pillRect.height / 2
        let path = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)

        let palette = self.palette
        palette.background.setFill()
        path.fill()

        palette.border.setStroke()
        path.lineWidth = DS.Stroke.hairline
        path.stroke()

        let font = pillFont
        var cursorX = pillRect.minX + Self.horizontalInnerPadding

        // 绘制语义层级着色的 SF Symbol 图标
        if let rawIcon = symbolImage(for: font) {
            let iconSize = rawIcon.size
            let iconColor = palette.icon
            let tintedIcon = NSImage(size: iconSize, flipped: false) { rect in
                rawIcon.draw(in: rect)
                iconColor.set()
                rect.fill(using: .sourceAtop)
                return true
            }
            let iconRect = NSRect(
                x: cursorX,
                y: pillRect.midY - iconSize.height / 2,
                width: iconSize.width,
                height: iconSize.height
            )
            tintedIcon.draw(in: iconRect)
            cursorX += ceil(iconSize.width) + Self.iconTitleGap
        }

        // 未超宽时直接 draw(at:) 避免中文 PingFang 字距微差触发误截断成「…」；超宽时再居中省略
        let titleSize = (token.title as NSString).size(withAttributes: [.font: font])
        let drawY = floor(pillRect.midY - titleSize.height / 2)
        if ceil(titleSize.width) <= Self.maxTitleWidth {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: palette.text
            ]
            (token.title as NSString).draw(at: NSPoint(x: floor(cursorX), y: drawY), withAttributes: attrs)
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: palette.text,
                .paragraphStyle: paragraph
            ]
            let availableWidth = max(0, pillRect.maxX - Self.horizontalInnerPadding - cursorX)
            let textRect = NSRect(
                x: floor(cursorX),
                y: drawY,
                width: ceil(availableWidth),
                height: ceil(titleSize.height)
            )
            (token.title as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        }
    }
}
