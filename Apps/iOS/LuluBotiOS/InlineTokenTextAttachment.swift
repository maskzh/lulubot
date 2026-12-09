import LuluBotCore
import LuluBotDesign
import UIKit

/// 输入框内的原子化微胶囊标签附件（单字符 `\u{FFFC}`，与 Mac `InlineTokenAttachmentCell` 算法同构）：
/// - 支持一次退格整块删除、原生撤销恢复、矢量 Retina 清晰度
/// - 自动适配浅/深色外观与 Dynamic Type，与正文基线齐平零跳高
@MainActor
final class InlineTokenTextAttachment: NSTextAttachment {
    /// 图标相对胶囊标题字号的缩放系数（与 Mac 端及已发送气泡严格同比例）
    private static let symbolScaleRatio: CGFloat = DS.Control.inlinePillIconSize / DS.Control.inlinePillFontSize
    /// 标题绘制宽度防截断余量（pt，与 Mac 端 `+ 2` 同构）
    private static let titleWidthBuffer: CGFloat = DS.Spacing.xxs

    let token: InlineToken

    init(token: InlineToken, bodyFont: UIFont, traitCollection: UITraitCollection) {
        self.token = token
        super.init(data: nil, ofType: nil)
        updateAppearance(bodyFont: bodyFont, traitCollection: traitCollection)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 按当前正文字体与外观特征重新计算基线尺寸并矢量重绘微胶囊
    func updateAppearance(bodyFont: UIFont, traitCollection: UITraitCollection) {
        let pillFont = Self.pillFont(for: bodyFont, traitCollection: traitCollection)
        let palette = DS.SemanticColor.uiPalette(for: token.kind).resolved(with: traitCollection)
        let symbolImage = Self.symbolImage(named: token.symbol, font: pillFont, tintColor: palette.icon)

        let lineHeight = bodyFont.ascender - bodyFont.descender
        let pillHeight = max(DS.Control.composerInlinePillMinHeight, ceil(lineHeight + bodyFont.leading))

        let titleSize = (token.title as NSString).size(withAttributes: [.font: pillFont])
        let clampedTitleWidth = min(ceil(titleSize.width) + Self.titleWidthBuffer, DS.Control.composerInlinePillMaxTitleWidth)
        let iconWidth = ceil(symbolImage?.size.width ?? pillFont.pointSize)
        let pillWidth = DS.Control.composerInlinePillHorizontalPadding * 2
            + iconWidth
            + DS.Control.composerInlinePillIconGap
            + clampedTitleWidth
        let totalWidth = pillWidth + DS.Control.composerInlinePillOuterGap * 2

        // 超出字面高度的部分上下均分，使胶囊相对正文基线垂直居中（UIKit attachment bounds 的 Y 轴相对基线向上）
        let verticalOverflow = max(0, pillHeight - lineHeight)
        let baselineOffsetY = bodyFont.descender - verticalOverflow / 2
        self.bounds = CGRect(x: 0, y: baselineOffsetY, width: totalWidth, height: pillHeight)
        self.image = Self.renderImage(
            title: token.title,
            symbolImage: symbolImage,
            pillFont: pillFont,
            palette: palette,
            size: CGSize(width: totalWidth, height: pillHeight),
            traitCollection: traitCollection
        )
    }

    private static func pillFont(for bodyFont: UIFont, traitCollection: UITraitCollection) -> UIFont {
        let size = UIFontMetrics(forTextStyle: .body)
            .scaledValue(for: DS.Control.inlinePillFontSize, compatibleWith: traitCollection)
        let descriptor = bodyFont.fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.medium]
        ])
        return UIFont(descriptor: descriptor, size: size)
    }

    private static func symbolImage(named name: String, font: UIFont, tintColor: UIColor) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: font.pointSize * Self.symbolScaleRatio, weight: .semibold)
        return UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(tintColor, renderingMode: .alwaysOriginal)
    }

    private static func renderImage(
        title: String,
        symbolImage: UIImage?,
        pillFont: UIFont,
        palette: DS.SemanticColor.UIPillPalette,
        size: CGSize,
        traitCollection: UITraitCollection
    ) -> UIImage {
        let format = UIGraphicsImageRendererFormat(for: traitCollection)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            // 垂直方向内缩半个描边线宽，防止 0.75pt 描边在图片上下边缘被裁切
            let pillRect = CGRect(origin: .zero, size: size)
                .insetBy(dx: DS.Control.composerInlinePillOuterGap, dy: DS.Stroke.hairline / 2)
            let path = UIBezierPath(roundedRect: pillRect, cornerRadius: pillRect.height / 2)

            palette.background.setFill()
            path.fill()

            palette.border.setStroke()
            path.lineWidth = DS.Stroke.hairline
            path.stroke()

            var cursorX = pillRect.minX + DS.Control.composerInlinePillHorizontalPadding
            if let symbolImage {
                let iconSize = symbolImage.size
                let iconRect = CGRect(
                    x: cursorX,
                    y: pillRect.midY - iconSize.height / 2,
                    width: iconSize.width,
                    height: iconSize.height
                )
                symbolImage.draw(in: iconRect)
                cursorX += ceil(iconSize.width) + DS.Control.composerInlinePillIconGap
            }

            // 未超宽时直接 draw(at:) 避免中文 PingFang 字距微差触发误截断成「…」；超宽时再居中省略
            let titleSize = (title as NSString).size(withAttributes: [.font: pillFont])
            let drawY = floor(pillRect.midY - titleSize.height / 2)
            if ceil(titleSize.width) <= DS.Control.composerInlinePillMaxTitleWidth {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: pillFont,
                    .foregroundColor: palette.text
                ]
                (title as NSString).draw(at: CGPoint(x: floor(cursorX), y: drawY), withAttributes: attrs)
            } else {
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineBreakMode = .byTruncatingMiddle
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: pillFont,
                    .foregroundColor: palette.text,
                    .paragraphStyle: paragraph
                ]
                let availableWidth = max(0, pillRect.maxX - DS.Control.composerInlinePillHorizontalPadding - cursorX)
                let textRect = CGRect(
                    x: floor(cursorX),
                    y: drawY,
                    width: ceil(availableWidth),
                    height: ceil(titleSize.height)
                )
                (title as NSString).draw(
                    with: textRect,
                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                    attributes: attrs,
                    context: nil
                )
            }
        }
    }
}
