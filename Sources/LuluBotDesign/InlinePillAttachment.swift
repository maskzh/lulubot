#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import Litext
import LuluBotCore

/// 气泡正文里的行内胶囊附件：在 CoreText 里只占正文字面高度（上升 + 下降），行高与纯文字行完全一致；
/// 胶囊比字面高出的部分由 `InlinePillView` 上下均分画出去，与输入框胶囊相对正文的位置相同
@MainActor
final class InlinePillAttachment: TextLabel.Attachment {
    let token: InlineToken

    /// - Parameters:
    ///   - metrics: 共用度量（宽度含左右外留白，高度是胶囊可见高度）
    ///   - bodyAscent / bodyDescent: 正文字体的上升与下降，决定附件在排版里占的高度
    init(token: InlineToken, metrics: InlinePillMetrics, bodyAscent: CGFloat, bodyDescent: CGFloat, view: InlinePillView?) {
        self.token = token
        super.init()
        size = CGSize(width: metrics.size.width, height: bodyAscent + bodyDescent)
        descent = bodyDescent
        self.view = view
    }
}

/// 胶囊附件视图：用共用绘制器画 `.onAccent` 胶囊，点按 / 悬停 / 菜单按 `InlinePillActions` 执行
@MainActor
final class InlinePillView: TranscriptPlatformView, TextLabel.AttachmentRepresentable {
    let token: InlineToken
    let actions: InlinePillActions
    private let pillFont: CTFont
    /// 胶囊可见高度（比排版占位高出的部分上下均分）
    private let pillHeight: CGFloat
    /// 复制选区时标签前后补的分隔（与 `joinedText` 规则一致，避免与相邻文字粘连）
    private let copyText: String
    weak var host: TranscriptInlineTextView?

    private var isHovering = false {
        didSet { if isHovering != oldValue { setNeedsDisplayCompat() } }
    }

    init(token: InlineToken, actions: InlinePillActions, pillFont: CTFont, pillHeight: CGFloat, leadingSeparator: Bool, trailingSeparator: Bool) {
        self.token = token
        self.actions = actions
        self.pillFont = pillFont
        self.pillHeight = pillHeight
        copyText = (leadingSeparator ? " " : "") + "@\(token.title)" + (trailingSeparator ? " " : "")
        super.init(frame: .zero)
        #if canImport(UIKit)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        if actions.isInteractive {
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
        }
        if !actions.menuItems.isEmpty {
            addInteraction(UIContextMenuInteraction(delegate: self))
        }
        isAccessibilityElement = true
        accessibilityLabel = token.title
        accessibilityTraits = actions.isInteractive ? .button : .staticText
        #elseif canImport(AppKit)
        toolTip = actions.helpText
        setAccessibilityElement(true)
        setAccessibilityLabel(token.title)
        setAccessibilityRole(actions.isInteractive ? .button : .staticText)
        #endif
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    /// Litext 每次排版把视图放到附件占位矩形上：这里按胶囊可见高度上下外扩，让整只胶囊都在视图内
    override var frame: CGRect {
        get { super.frame }
        set {
            let overflow = max(0, pillHeight - newValue.height)
            super.frame = newValue.insetBy(dx: 0, dy: -overflow / 2)
        }
    }

    func attributedStringRepresentation() -> NSAttributedString {
        NSAttributedString(string: copyText)
    }

    private func drawPill(in context: CGContext) {
        let isDark: Bool
        #if canImport(UIKit)
        isDark = traitCollection.userInterfaceStyle == .dark
        #elseif canImport(AppKit)
        isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        #endif
        let colors = InlinePillStyle.onAccent.colors(for: token.kind, isDark: isDark, isHovering: isHovering && actions.isInteractive)
        InlinePillRenderer.draw(token: token, in: context, rect: bounds, pillFont: pillFont, colors: colors)
    }

    private func setNeedsDisplayCompat() {
        #if canImport(UIKit)
        setNeedsDisplay()
        #elseif canImport(AppKit)
        needsDisplay = true
        #endif
    }

    private func performPrimary() {
        host?.actionHandler.performPrimary(actions, from: self)
    }

    private func perform(_ item: InlinePillActions.MenuItem) {
        host?.actionHandler.perform(item, token: token, from: self)
    }

    #if canImport(UIKit)
    override func draw(_: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        drawPill(in: context)
    }

    @objc private func handleTap() {
        performPrimary()
    }
    #elseif canImport(AppKit)
    override var isFlipped: Bool { true }

    override func draw(_: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        drawPill(in: context)
    }

    private var trackingArea: NSTrackingArea?
    private var isPressed = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) { isHovering = true }
    override func mouseExited(with _: NSEvent) { isHovering = false }

    override func resetCursorRects() {
        if actions.isInteractive { addCursorRect(bounds, cursor: .pointingHand) }
    }

    /// 按下不交给正文（不开始划选），抬起时仍在胶囊内才执行，与系统按钮一致
    override func mouseDown(with _: NSEvent) {
        isPressed = actions.isInteractive
    }

    override func mouseUp(with event: NSEvent) {
        defer { isPressed = false }
        guard isPressed, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        performPrimary()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !actions.menuItems.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        for item in actions.menuItems {
            let menuItem = NSMenuItem(title: item.title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
            menuItem.image = NSImage(systemSymbolName: item.systemImage, accessibilityDescription: nil)
            menuItem.target = self
            menuItem.representedObject = MenuItemBox(item)
            menu.addItem(menuItem)
        }
        return menu
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? MenuItemBox else { return }
        perform(box.item)
    }

    /// 菜单项载荷（`representedObject` 需要对象）
    private final class MenuItemBox: NSObject {
        let item: InlinePillActions.MenuItem
        init(_ item: InlinePillActions.MenuItem) { self.item = item }
    }
    #endif
}

#if canImport(UIKit)
extension InlinePillView: UIContextMenuInteractionDelegate {
    func contextMenuInteraction(_: UIContextMenuInteraction, configurationForMenuAtLocation _: CGPoint) -> UIContextMenuConfiguration? {
        UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            guard let self else { return nil }
            return UIMenu(children: actions.menuItems.map { item in
                UIAction(title: item.title, image: UIImage(systemName: item.systemImage)) { [weak self] _ in
                    self?.perform(item)
                }
            })
        }
    }
}
#endif
