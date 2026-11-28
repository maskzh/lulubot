import AppKit
import AgentBotCore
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

    private nonisolated static let horizontalOuterGap: CGFloat = 2
    private nonisolated static let horizontalInnerPadding: CGFloat = 6
    private nonisolated static let iconTitleGap: CGFloat = 4
    private nonisolated static let maxTitleWidth: CGFloat = 156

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
        let size = max(10.5, base.pointSize - 2)
        let desc = base.fontDescriptor.addingAttributes([
            .traits: [NSFontDescriptor.TraitKey.weight: NSFont.Weight.medium]
        ])
        return NSFont(descriptor: desc, size: size) ?? NSFont.systemFont(ofSize: size, weight: .medium)
    }

    private nonisolated var tintColor: NSColor {
        switch token.kind {
        case .screenshot: return .systemIndigo
        case .image, .file, .url: return .systemBlue
        case .video: return .systemPink
        case .audio: return .systemOrange
        case .selection: return .systemOrange
        case .reminders: return .systemBlue
        case .calendar: return .systemRed
        case .notes: return .systemOrange
        case .shortcuts: return .systemIndigo
        case .memory: return .systemPurple
        case .tool, .skill, .bot: return BrandTheme.nsAccent
        }
    }

    private nonisolated func symbolImage(for font: NSFont) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize * 0.86, weight: .semibold)
        return NSImage(systemSymbolName: token.symbol, accessibilityDescription: token.title)?
            .withSymbolConfiguration(config)
    }

    override func cellSize() -> NSSize {
        let base = bodyFont
        let font = pillFont
        // 严格不超过正文行高（ascender - descender），确保单行输入框永不被胶囊撑高
        let pillHeight = max(14, floor(base.ascender - base.descender))

        let titleSize = (token.title as NSString).size(withAttributes: [.font: font])
        let clampedTitleWidth = min(ceil(titleSize.width) + 2, Self.maxTitleWidth)
        let iconWidth = ceil(symbolImage(for: font)?.size.width ?? 11)
        let pillWidth = Self.horizontalInnerPadding * 2 + iconWidth + Self.iconTitleGap + clampedTitleWidth
        return NSSize(width: pillWidth + Self.horizontalOuterGap * 2, height: pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        let base = bodyFont
        // 胶囊底部对齐正文 descender，顶部自然落在 ascender 内，行高零膨胀
        return NSPoint(x: 0, y: base.descender)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let pillRect = cellFrame.insetBy(dx: Self.horizontalOuterGap, dy: 0)
        let radius = pillRect.height / 2
        let path = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)

        let tint = tintColor
        tint.withAlphaComponent(0.15).setFill()
        path.fill()

        tint.withAlphaComponent(0.32).setStroke()
        path.lineWidth = 0.75
        path.stroke()

        let font = pillFont
        var cursorX = pillRect.minX + Self.horizontalInnerPadding

        // 绘制带品牌/语义着色的 SF Symbol 图标
        if let rawIcon = symbolImage(for: font) {
            let iconSize = rawIcon.size
            let tintedIcon = NSImage(size: iconSize, flipped: false) { rect in
                rawIcon.draw(in: rect)
                tint.set()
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
                .foregroundColor: tint
            ]
            (token.title as NSString).draw(at: NSPoint(x: floor(cursorX), y: drawY), withAttributes: attrs)
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingMiddle
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: tint,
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
