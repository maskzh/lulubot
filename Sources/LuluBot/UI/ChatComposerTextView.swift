import AppKit
import LuluBotClient
import LuluBotCore
import QuickLookUI
import LuluBotDesign
import SwiftUI

/// 原生 AppKit 富媒体内联输入框（对齐 Apple Messages + Cursor 体验）：
/// - 支持原子化 `InlineTokenAttachment` 微胶囊（一次 Backspace 整块删除、方向键整块跳过、原生 ⌘Z 撤销、悬停看摘要）
/// - 完整尊重中文输入法（IME）组字态 `hasMarkedText()`，选词回车绝不误发送
/// - `Enter` 发送 / 确认 `@` 候选项，`⇧Enter` 插入换行
/// - `⌘C` 自动转为可读 `@标题` 文本；`⌘V` 智能识别图片/文件自动转为内联胶囊
struct ChatComposerTextView: NSViewRepresentable {
    let draft: ComposerDraft
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let focusRevision: Int
    let isMentionMenuOpen: Bool
    let onSegmentsChanged: ([MessageSegment]) -> Void
    let onSubmit: () -> Void
    let onMentionMoveUp: () -> Void
    let onMentionMoveDown: () -> Void
    let onMentionConfirm: () -> Void
    let onMentionDismiss: () -> Void
    let onPasteMediaFromClipboard: () -> Bool
    let onDropFileURLs: ([URL]) -> Void
    let onFocusChanged: (Bool) -> Void

    /// 最多显示约 7 行，超出后滚动
    private static let maxHeight: CGFloat = 148
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 遵循 macOS 系统字体大小设置的正文字体
    static var preferredBodyFont: NSFont {
        NSFont.preferredFont(forTextStyle: .body)
    }

    /// 随系统正文字号自适应的单行最小高度（上下留白由外层胶囊统一居中分配，保证单行严格等高 36pt）
    static var preferredMinHeight: CGFloat {
        let font = preferredBodyFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(18, lineHeight)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true

        let textView = ComposerNSTextView()
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        textView.drawsBackground = false
        // 允许内联 NSTextAttachment，但通过自定义 paste 保持纯文本粘贴
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = Self.preferredBodyFont
        textView.textColor = .labelColor
        textView.insertionPointColor = BrandTheme.nsAccent
        textView.defaultParagraphStyle = Self.defaultParagraphStyle
        textView.typingAttributes = Self.defaultTypingAttributes
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.placeholderString = placeholder
        textView.registerForDraggedTypes([.fileURL, .URL, .png, .tiff])

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        context.coordinator.applyDraft(draft)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.placeholderString = placeholder

        let currentBodyFont = Self.preferredBodyFont
        let fontChanged = context.coordinator.lastDynamicTypeSize != dynamicTypeSize
            || context.coordinator.lastFontPointSize != currentBodyFont.pointSize
        if fontChanged {
            context.coordinator.lastDynamicTypeSize = dynamicTypeSize
            context.coordinator.lastFontPointSize = currentBodyFont.pointSize
            textView.font = currentBodyFont
            textView.defaultParagraphStyle = Self.defaultParagraphStyle
            textView.typingAttributes = Self.defaultTypingAttributes
            context.coordinator.refreshFontAttributes()
            context.coordinator.recalculateHeight()
        }

        // 仅在 AppState 侧发生程序化改写（切 Bot、插胶囊、发完清空、深链预填）时重写编辑器，打字时零重绘零光标跳动
        // 同一 Bot 的草稿在主窗口与独立窗口间共享：不在打字的输入框发现内容落后时同步一次
        let isTyping = textView.window?.isKeyWindow == true && textView.window?.firstResponder === textView
        if context.coordinator.lastAppliedRevision != draft.revision || context.coordinator.lastDraftBotKey != draft.botKey
            || (!isTyping && Self.extractSegments(from: textView.attributedString()) != draft.segments) {
            context.coordinator.applyDraft(draft)
        }

        if context.coordinator.lastFocusRevision != focusRevision {
            context.coordinator.lastFocusRevision = focusRevision
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    /// 锁定最小行高等于正文行高，确保删除胶囊后的空格（行内仅剩附件）时基线与行高完全不抖动
    static var defaultParagraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        let font = preferredBodyFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        style.minimumLineHeight = lineHeight
        return style
    }

    static var defaultTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: preferredBodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: defaultParagraphStyle
        ]
    }

    static func buildAttributedString(from segments: [MessageSegment]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let attrs = defaultTypingAttributes
        for segment in segments {
            switch segment {
            case .text(let s):
                if !s.isEmpty {
                    result.append(NSAttributedString(string: s, attributes: attrs))
                }
            case .token(let token):
                let attachment = InlineTokenAttachment(token: token)
                let tokenStr = NSMutableAttributedString(attachment: attachment)
                var tokenAttrs = attrs
                tokenAttrs[.toolTip] = token.detail ?? token.title
                tokenStr.addAttributes(tokenAttrs, range: NSRange(location: 0, length: tokenStr.length))
                result.append(tokenStr)
            }
        }
        return result
    }

    static func extractSegments(from attributed: NSAttributedString) -> [MessageSegment] {
        let length = attributed.length
        guard length > 0 else { return [] }
        var segments: [MessageSegment] = []
        var textBuffer = ""

        func flushText() {
            if !textBuffer.isEmpty {
                segments.append(.text(textBuffer))
                textBuffer = ""
            }
        }

        attributed.enumerateAttributes(in: NSRange(location: 0, length: length), options: []) { attrs, range, _ in
            if let tokenAttachment = attrs[.attachment] as? InlineTokenAttachment {
                flushText()
                segments.append(.token(tokenAttachment.token))
            } else {
                let slice = (attributed.string as NSString).substring(with: range)
                // 剔除意外残留的孤立对象占位符
                let cleaned = slice.replacingOccurrences(of: "\u{FFFC}", with: "")
                if !cleaned.isEmpty {
                    textBuffer += cleaned
                }
            }
        }
        flushText()
        return segments
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposerTextView
        weak var textView: ComposerNSTextView?
        weak var scrollView: NSScrollView?
        var lastFocusRevision: Int = -1
        var lastAppliedRevision: Int = -1
        var lastDraftBotKey: String = ""
        var lastDynamicTypeSize: DynamicTypeSize?
        var lastFontPointSize: CGFloat = 0
        private var isApplyingProgrammatically = false

        init(parent: ChatComposerTextView) {
            self.parent = parent
        }

        func applyDraft(_ draft: ComposerDraft) {
            guard let textView, let storage = textView.textStorage else { return }
            lastAppliedRevision = draft.revision
            lastDraftBotKey = draft.botKey

            isApplyingProgrammatically = true
            let built = ChatComposerTextView.buildAttributedString(from: draft.segments)
            storage.setAttributedString(built)
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
            textView.setSelectedRange(NSRange(location: storage.length, length: 0))
            isApplyingProgrammatically = false
            recalculateHeight()
            textView.needsDisplay = true
        }

        func refreshFontAttributes() {
            guard let textView, let storage = textView.textStorage, !textView.hasMarkedText() else { return }
            let full = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttributes(ChatComposerTextView.defaultTypingAttributes, range: full)
            storage.endEditing()
            textView.layoutManager?.invalidateLayout(forCharacterRange: full, actualCharacterRange: nil)
            textView.needsDisplay = true
        }

        func textDidChange(_ notification: Notification) {
            guard !isApplyingProgrammatically, let textView else { return }
            textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
            let segments = ChatComposerTextView.extractSegments(from: textView.attributedString())
            parent.onSegmentsChanged(segments)
            recalculateHeight()
            textView.needsDisplay = true
        }

        func recalculateHeight() {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return
            }
            layoutManager.ensureLayout(for: container)
            let minH = ChatComposerTextView.preferredMinHeight
            let used = ceil(layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2)
            let clamped = min(max(used, minH), ChatComposerTextView.maxHeight)
            scrollView?.hasVerticalScroller = used > ChatComposerTextView.maxHeight
            if abs(parent.measuredHeight - clamped) > 1.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

/// 自定义 NSTextView：拦截 Enter / ⇧Enter / @ 菜单方向键 / ⌘C 可读文本拷贝 / ⌘V 媒体粘贴 / 点击微胶囊调起官方 Quick Look，完整尊重 IME 组字态
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ChatComposerTextView.Coordinator?
    private var pillTrackingArea: NSTrackingArea?
    var placeholderString: String = "" {
        didSet {
            if oldValue != placeholderString { needsDisplay = true }
        }
    }

    /// 禁用 NSTextView 内置的 Quick Look 接管（其默认只认 fileWrapper，会抢走响应链导致 0 项），统一交由 FloatingPanel -> QuickLookPresenter 处理
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        false
    }

    /// 焦点变化回报给 SwiftUI：失焦时收起 `@` 菜单，重新聚焦再弹出
    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { coordinator?.parent.onFocusChanged(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { coordinator?.parent.onFocusChanged(false) }
        return resigned
    }

    /// IME 组字（marked text）变化时同步重算高度：拼音换行到第二行时输入框即时增高，不把组字当正式内容
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        coordinator?.recalculateHeight()
        needsDisplay = true
    }

    /// 结束组字（选词或取消）后同样重算，避免高度停留在组字态
    override func unmarkText() {
        super.unmarkText()
        coordinator?.recalculateHeight()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = pillTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        pillTrackingArea = area
    }

    /// 输入框内联微胶囊命中检测的水平容差（pt），避免点在胶囊左右边缘或外留白上落入相邻空格
    private static let tokenHitHorizontalSlop: CGFloat = 4
    /// 输入框内联微胶囊命中检测的垂直容差（pt），覆盖单行微偏上/偏下的点击
    private static let tokenHitVerticalSlop: CGFloat = 4

    private enum ComposerTokenHit {
        case url(URL, NSRect)
        case textDetail(InlineToken, String, NSRect)
    }

    private func interactiveToken(at point: NSPoint) -> ComposerTokenHit? {
        guard let layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        layoutManager.ensureLayout(for: container)
        let origin = textContainerOrigin
        let fullRange = NSRange(location: 0, length: storage.length)

        var bestMatch: (hit: ComposerTokenHit, distanceSquared: CGFloat)?

        // 直接遍历所有内联胶囊附件并基于行矩形外扩命中，避免 glyphIndex(for:) 在胶囊边缘误落入相邻空格导致点空
        storage.enumerateAttribute(.attachment, in: fullRange, options: []) { value, charRange, _ in
            guard let attachment = value as? InlineTokenAttachment else { return }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
            guard glyphRange.length > 0, glyphRange.location < layoutManager.numberOfGlyphs else { return }

            var glyphRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: container)
            let lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphRange.location, effectiveRange: nil)
            glyphRect.origin.x += origin.x
            glyphRect.origin.y += origin.y
            let minY = min(glyphRect.minY, lineRect.minY + origin.y)
            let maxY = max(glyphRect.maxY, lineRect.maxY + origin.y)
            let expandedRect = NSRect(
                x: glyphRect.minX - Self.tokenHitHorizontalSlop,
                y: minY - Self.tokenHitVerticalSlop,
                width: glyphRect.width + Self.tokenHitHorizontalSlop * 2,
                height: (maxY - minY) + Self.tokenHitVerticalSlop * 2
            )
            guard expandedRect.contains(point) else { return }

            let token = attachment.token
            let candidate: ComposerTokenHit?
            if let url = token.openURL,
               token.kind == .url || FileManager.default.fileExists(atPath: url.path) {
                candidate = .url(url, glyphRect)
            } else if let text = token.previewableDetailText {
                candidate = .textDetail(token, text, glyphRect)
            } else {
                candidate = nil
            }
            guard let candidate else { return }

            let dx = point.x - glyphRect.midX
            let dy = point.y - glyphRect.midY
            let distSq = dx * dx + dy * dy
            if bestMatch == nil || distSq < bestMatch!.distanceSquared {
                bestMatch = (candidate, distSq)
            }
        }
        return bestMatch?.hit
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if interactiveToken(at: point) != nil {
            NSCursor.pointingHand.set()
            return
        }
        super.mouseMoved(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, let hit = interactiveToken(at: point) {
            switch hit {
            case .url(let url, let rect):
                let screenRect = window.map { $0.convertToScreen(convert(rect, to: nil)) }
                QuickLookPresenter.shared.preview(url: url, sourceScreenRect: screenRect)
            case .textDetail(let token, let text, let rect):
                if let window {
                    let screenRect = window.convertToScreen(convert(rect, to: nil))
                    InlineTokenDetailPresenter.shared.toggle(
                        token: token,
                        text: text,
                        anchorScreenRect: screenRect,
                        in: window,
                        alignment: .leading,
                        preferredEdge: .above
                    )
                }
            }
            return
        }
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if textStorage?.length == 0 && !hasMarkedText() && !placeholderString.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? ChatComposerTextView.preferredBodyFont,
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let inset = textContainerInset
            let pad = textContainer?.lineFragmentPadding ?? 2
            let point = NSPoint(x: inset.width + pad, y: inset.height)
            (placeholderString as NSString).draw(at: point, withAttributes: attrs)
        }
    }

    override func writeSelection(to pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if type == .string {
            let range = selectedRange()
            guard range.length > 0, let storage = textStorage else { return false }
            let slice = storage.attributedSubstring(from: range)
            let plain = ChatComposerTextView.extractSegments(from: slice).plainText
            pboard.setString(plain, forType: .string)
            return true
        }
        return super.writeSelection(to: pboard, type: type)
    }

    override func paste(_ sender: Any?) {
        // 剪贴板包含文件或图片时优先转为内联胶囊；纯文本走无格式粘贴
        let pb = NSPasteboard.general
        let hasFileURL = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.isEmpty == false
        let hasImageOnly = !hasFileURL && NSImage(pasteboard: pb) != nil && (pb.string(forType: .string)?.isEmpty ?? true)
        if (hasFileURL || hasImageOnly), coordinator?.parent.onPasteMediaFromClipboard() == true {
            return
        }
        pasteAsPlainText(sender)
    }

    // MARK: - 输入框直接拖入图片、视频、音频与文件

    private func draggedMediaURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !fileURLs.isEmpty {
            return fileURLs
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("dropped-\(UUID().uuidString.prefix(6)).png")
            if (try? png.write(to: tempURL, options: .atomic)) != nil {
                return [tempURL]
            }
        }
        return []
    }

    private func hasSupportedDraggedMedia(_ pasteboard: NSPasteboard) -> Bool {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return true
        }
        return NSImage(pasteboard: pasteboard) != nil
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        if hasSupportedDraggedMedia(sender.draggingPasteboard) {
            return true
        }
        return super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let urls = draggedMediaURLs(from: sender.draggingPasteboard)
        if !urls.isEmpty {
            coordinator?.parent.onDropFileURLs(urls)
            return true
        }
        return super.performDragOperation(sender)
    }

    override func keyDown(with event: NSEvent) {
        // 输入法正在组字（如拼音候选框打开）时全部交回系统 IME，绝不抢回车或方向键
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let modifiers = ShortcutModifiers(event.modifierFlags)
        let isMentionOpen = coordinator?.parent.isMentionMenuOpen ?? false

        if isMentionOpen, let nav = KeyboardShortcutMatcher.listNavigation(for: event, acceptTab: true) {
            switch nav {
            case .moveUp:
                coordinator?.parent.onMentionMoveUp()
            case .moveDown:
                coordinator?.parent.onMentionMoveDown()
            case .confirm:
                coordinator?.parent.onMentionConfirm()
            case .cancel:
                coordinator?.parent.onMentionDismiss()
            case .expand, .collapse:
                break
            }
            return
        }

        // 标准终端/Emacs 编辑控制键：⌃J 换行、⌃W 向后删词、⌃U 删至行首
        if let editAction = KeyboardShortcutMatcher.composerEditAction(for: event) {
            switch editAction {
            case .insertNewline:
                insertNewline(nil)
            case .deleteWordBackward:
                deleteWordBackward(nil)
            case .deleteToBeginningOfLine:
                deleteToBeginningOfLine(nil)
            }
            return
        }

        // Return / Keypad Enter：单独按或 ⌘↩ 发送，⇧↩ / ⌥↩ 插入换行
        if event.keyCode == KeyboardShortcutMatcher.KeyCode.returnKey
            || event.keyCode == KeyboardShortcutMatcher.KeyCode.keypadEnter {
            if modifiers == .shift || modifiers == .option {
                insertNewline(nil)
                return
            }
            if modifiers.isEmpty || modifiers == .command {
                coordinator?.parent.onSubmit()
                return
            }
        }

        super.keyDown(with: event)
    }
}
