import AppKit
import SwiftUI

/// 原生 AppKit 多行输入框封装（对齐 Apple Messages 手感）：
/// - 正确识别中文输入法（IME）组字态 `hasMarkedText()`，选词回车绝不误发送
/// - `Enter` 发送 / 确认 `@` 候选项，`⇧Enter` 插入换行
/// - `@` 菜单打开时接管 `↑` / `↓` / `Tab` / `Enter` / `Esc`
/// - `⌘V` 智能识别剪贴板图片与文件，自动转为附件；纯文本正常粘贴
struct ChatComposerTextView: NSViewRepresentable {
    @Binding var text: String
    @Binding var measuredHeight: CGFloat
    let placeholder: String
    let focusRevision: Int
    let isMentionMenuOpen: Bool
    let onSubmit: () -> Void
    let onMentionMoveUp: () -> Void
    let onMentionMoveDown: () -> Void
    let onMentionConfirm: () -> Void
    let onMentionDismiss: () -> Void
    let onPasteMediaFromClipboard: () -> Bool

    /// 单行文本区高度（13pt 行高 16 + 上下各 4）
    private static let minHeight: CGFloat = 24
    /// 最多显示约 7 行，超出后滚动
    private static let maxHeight: CGFloat = 128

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
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.textContainerInset = NSSize(width: 0, height: 4)
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.placeholderString = placeholder

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = context.coordinator.textView else { return }
        textView.placeholderString = placeholder

        if textView.string != text {
            textView.string = text
            textView.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.recalculateHeight()
        }

        if context.coordinator.lastFocusRevision != focusRevision {
            context.coordinator.lastFocusRevision = focusRevision
            DispatchQueue.main.async {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ChatComposerTextView
        weak var textView: ComposerNSTextView?
        weak var scrollView: NSScrollView?
        var lastFocusRevision: Int = -1

        init(parent: ChatComposerTextView) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
            recalculateHeight()
            textView.needsDisplay = true
        }

        func recalculateHeight() {
            guard let textView, let layoutManager = textView.layoutManager, let container = textView.textContainer else {
                return
            }
            layoutManager.ensureLayout(for: container)
            let used = layoutManager.usedRect(for: container).height + textView.textContainerInset.height * 2
            let clamped = min(max(used, ChatComposerTextView.minHeight), ChatComposerTextView.maxHeight)
            scrollView?.hasVerticalScroller = used > ChatComposerTextView.maxHeight
            if abs(parent.measuredHeight - clamped) > 0.5 {
                DispatchQueue.main.async {
                    self.parent.measuredHeight = clamped
                }
            }
        }
    }
}

/// 自定义 NSTextView：拦截 Enter / ⇧Enter / @ 菜单方向键 / ⌘V 媒体粘贴，同时完整尊重 IME 组字态
final class ComposerNSTextView: NSTextView {
    weak var coordinator: ChatComposerTextView.Coordinator?
    var placeholderString: String = "" {
        didSet {
            if oldValue != placeholderString { needsDisplay = true }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty && !hasMarkedText() && !placeholderString.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.placeholderTextColor
            ]
            let inset = textContainerInset
            let pad = textContainer?.lineFragmentPadding ?? 2
            let point = NSPoint(x: inset.width + pad, y: inset.height)
            (placeholderString as NSString).draw(at: point, withAttributes: attrs)
        }
    }

    override func paste(_ sender: Any?) {
        // 剪贴板包含文件或图片时优先转为附件（类似 Apple Messages 粘贴图片）；纯文本走默认粘贴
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
