import LuluBotCore
import LuluBotDesign
import UIKit

/// 输入框内的原子化微胶囊标签附件（单字符 `\u{FFFC}`）：
/// - 支持一次退格整块删除、原生撤销恢复
/// - 度量与绘制交给两端共用的 `InlinePillRenderer`，外观或 Dynamic Type 变化时重新生成图片
@MainActor
final class InlineTokenTextAttachment: NSTextAttachment {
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
        let pillFont = InlinePillRenderer.pillFont(forBody: bodyFont, traitCollection: traitCollection)
        let metrics = InlinePillRenderer.metrics(token: token, bodyFont: bodyFont, pillFont: pillFont)
        let colors = InlinePillStyle.composer.colors(for: token.kind, isDark: traitCollection.userInterfaceStyle == .dark)
        bounds = CGRect(x: 0, y: metrics.baselineOffset, width: metrics.size.width, height: metrics.size.height)

        let format = UIGraphicsImageRendererFormat(for: traitCollection)
        format.opaque = false
        let token = self.token
        image = UIGraphicsImageRenderer(size: metrics.size, format: format).image { context in
            InlinePillRenderer.draw(
                token: token,
                in: context.cgContext,
                rect: CGRect(origin: .zero, size: metrics.size),
                pillFont: pillFont,
                colors: colors
            )
        }
    }
}
