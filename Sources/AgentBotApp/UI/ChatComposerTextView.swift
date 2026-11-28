import AppKit
import AgentBotCore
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

    /// 最多显示约 7 行，超出后滚动
    private static let maxHeight: CGFloat = 148
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// 遵循 macOS 系统字体大小设置的正文字体
    static var preferredBodyFont: NSFont {
        NSFont.preferredFont(forTextStyle: .body)
    }

    /// 随系统正文字号自适应的单行最小高度（上下各留 5pt）
    static var preferredMinHeight: CGFloat {
        let font = preferredBodyFont
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        return max(26, lineHeight + 10)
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
        textView.insertionPointColor = .controlAccentColor
        textView.typingAttributes = Self.defaultTypingAttributes
        textView.textContainerInset = NSSize(width: 0, height: 5)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.placeholderString = placeholder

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
            textView.typingAttributes = Self.defaultTypingAttributes
            context.coordinator.refreshFontAttributes()
            context.coordinator.recalculateHeight()
        }

        // 仅在 AppState 侧发生程序化改写（切 Bot、插胶囊、发完清空、深链预填）时重写编辑器，打字时零重绘零光标跳动
        if context.coordinator.lastAppliedRevision != draft.revision || context.coordinator.lastDraftBotKey != draft.botKey {
            context.coordinator.applyDraft(draft)
        }

        if context.coordinator.lastFocusRevision != focusRevision {
            context.coordinator.lastFocusRevision = focusRevision
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    static var defaultTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: preferredBodyFont,
            .foregroundColor: NSColor.labelColor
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

/// 自定义 NSTextView：拦截 Enter / ⇧Enter / @ 菜单方向键 / ⌘C 可读文本拷贝 / ⌘V 媒体粘贴，完整尊重 IME 组字态
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ChatComposerTextView.Coordinator?
    var placeholderString: String = "" {
        didSet {
            if oldValue != placeholderString { needsDisplay = true }
        }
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

    override func keyDown(with event: NSEvent) {
        // 输入法正在组字（如拼音候选框打开）时全部交回系统 IME，绝不抢回车或方向键
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let isMentionOpen = coordinator?.parent.isMentionMenuOpen ?? false

        if isMentionOpen {
            switch event.keyCode {
            case 126: // Up arrow
                coordinator?.parent.onMentionMoveUp()
                return
            case 125: // Down arrow
                coordinator?.parent.onMentionMoveDown()
                return
            case 48: // Tab
                coordinator?.parent.onMentionConfirm()
                return
            case 36, 76: // Return / Enter
                coordinator?.parent.onMentionConfirm()
                return
            case 53: // Esc
                coordinator?.parent.onMentionDismiss()
                return
            default:
                break
            }
        }

        // Return / Keypad Enter：单独按发送，Shift+Return 换行
        if event.keyCode == 36 || event.keyCode == 76 {
            if flags.contains(.shift) {
                insertNewline(nil)
                return
            }
            if flags.isEmpty || flags == .command {
                coordinator?.parent.onSubmit()
                return
            }
        }

        super.keyDown(with: event)
    }
}
