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

/// 矢量绘制的原子微胶囊单元：度量与绘制交给两端共用的 `InlinePillRenderer`，浅/深色随绘制时外观
final class InlineTokenAttachmentCell: NSTextAttachmentCell {
    let token: InlineToken

    init(token: InlineToken) {
        self.token = token
        super.init(textCell: token.title)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private nonisolated var metrics: InlinePillMetrics {
        let body = NSFont.preferredFont(forTextStyle: .body)
        return InlinePillRenderer.metrics(token: token, bodyFont: body, pillFont: InlinePillRenderer.pillFont(forBody: body))
    }

    override func cellSize() -> NSSize {
        metrics.size
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: metrics.baselineOffset)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        guard let context = NSGraphicsContext.current else { return }
        let cg = context.cgContext
        cg.saveGState()
        defer { cg.restoreGState() }
        // 绘制器按 y 轴向下排版；NSTextView 本身是翻转坐标，非翻转时就地翻一下
        if !context.isFlipped {
            cg.translateBy(x: 0, y: cellFrame.minY + cellFrame.maxY)
            cg.scaleBy(x: 1, y: -1)
        }
        let isDark = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        InlinePillRenderer.draw(
            token: token,
            in: cg,
            rect: cellFrame,
            pillFont: InlinePillRenderer.pillFont(forBody: NSFont.preferredFont(forTextStyle: .body)),
            colors: InlinePillStyle.composer.colors(for: token.kind, isDark: isDark)
        )
    }
}
