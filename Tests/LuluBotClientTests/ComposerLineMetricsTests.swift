#if os(macOS)
import AppKit
import LuluBotCore
import Testing
@testable import LuluBot

@Suite("Mac 输入框中英文混输行高与基线稳定")
@MainActor
struct ComposerLineMetricsTests {
    /// 允许的浮点误差上限（pt）
    private static let epsilon: CGFloat = 0.01

    private func makeConfiguredTextView() -> ComposerNSTextView {
        let textView = ComposerNSTextView(frame: NSRect(x: 0, y: 0, width: 360, height: 18))
        textView.isRichText = true
        textView.font = ChatComposerTextView.preferredBodyFont
        textView.defaultParagraphStyle = ChatComposerTextView.defaultParagraphStyle
        textView.typingAttributes = ChatComposerTextView.defaultTypingAttributes
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 2
        textView.textContainer?.widthTracksTextView = true
        return textView
    }

    private func measure(_ textView: ComposerNSTextView) -> (usedHeight: CGFloat, line0Height: CGFloat, baselineY: CGFloat) {
        let layoutManager = textView.layoutManager!
        let container = textView.textContainer!
        layoutManager.ensureLayout(for: container)
        let usedHeight = layoutManager.usedRect(for: container).height
        if layoutManager.numberOfGlyphs > 0 {
            let line0 = layoutManager.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil)
            let loc0 = layoutManager.location(forGlyphAt: 0)
            return (usedHeight, line0.height, loc0.y)
        }
        return (usedHeight, layoutManager.extraLineFragmentRect.height, 0)
    }

    @Test("单行英文、IME 拼音组字与中文上屏/回删时，行高与基线零抖动")
    func singleLineMixedInputDoesNotJitter() {
        let textView = makeConfiguredTextView()
        let attrs = ChatComposerTextView.defaultTypingAttributes

        let empty = measure(textView)

        textView.insertText("hello ", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.typingAttributes = attrs
        let english = measure(textView)

        textView.setMarkedText(
            "ni'hao",
            selectedRange: NSRange(location: 6, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let marked = measure(textView)

        textView.insertText("你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.typingAttributes = attrs
        let mixed = measure(textView)

        // 删除中文回到纯英文
        textView.deleteBackward(nil)
        textView.deleteBackward(nil)
        textView.typingAttributes = attrs
        let backToEnglish = measure(textView)

        #expect(abs(empty.usedHeight - english.usedHeight) < Self.epsilon)
        #expect(abs(english.usedHeight - marked.usedHeight) < Self.epsilon)
        #expect(abs(english.usedHeight - mixed.usedHeight) < Self.epsilon)
        #expect(abs(english.line0Height - mixed.line0Height) < Self.epsilon)
        #expect(abs(english.baselineY - marked.baselineY) < Self.epsilon)
        #expect(abs(english.baselineY - mixed.baselineY) < Self.epsilon)
        #expect(abs(english.baselineY - backToEnglish.baselineY) < Self.epsilon)
    }

    @Test("多行纯英文与中英混排的整体高度完全一致")
    func multiLineMixedInputKeepsStableTotalHeight() {
        let textView = makeConfiguredTextView()
        let samples = ["hello\nworld", "hello\n你好", "你好\nworld", "你好\n世界"]
        let heights = samples.map { text -> CGFloat in
            let built = ChatComposerTextView.buildAttributedString(from: [.text(text)])
            textView.textStorage?.setAttributedString(built)
            return measure(textView).usedHeight
        }
        for height in heights.dropFirst() {
            #expect(abs(height - heights[0]) < Self.epsilon)
        }
    }

    @Test("内联胶囊后删除空格或混输中英文时行高与文字基线不抖动")
    func inlinePillLineRemainsStable() {
        let textView = makeConfiguredTextView()
        let token = InlineToken(kind: .memory, title: "记忆", symbol: "brain", referenceName: "记忆")

        let pillOnly = ChatComposerTextView.buildAttributedString(from: [.token(token)])
        textView.textStorage?.setAttributedString(pillOnly)
        let onlyMetrics = measure(textView)

        let pillSpace = ChatComposerTextView.buildAttributedString(from: [.token(token), .text(" ")])
        textView.textStorage?.setAttributedString(pillSpace)
        let spaceMetrics = measure(textView)

        let pillLatin = ChatComposerTextView.buildAttributedString(from: [.token(token), .text("abc")])
        textView.textStorage?.setAttributedString(pillLatin)
        let latinMetrics = measure(textView)
        let latinTextY = textView.layoutManager!.location(forGlyphAt: 1).y

        let pillMixed = ChatComposerTextView.buildAttributedString(from: [.token(token), .text("abc你好")])
        textView.textStorage?.setAttributedString(pillMixed)
        let mixedMetrics = measure(textView)
        let mixedTextY = textView.layoutManager!.location(forGlyphAt: 1).y

        #expect(abs(onlyMetrics.usedHeight - spaceMetrics.usedHeight) < Self.epsilon)
        #expect(abs(onlyMetrics.usedHeight - latinMetrics.usedHeight) < Self.epsilon)
        #expect(abs(onlyMetrics.usedHeight - mixedMetrics.usedHeight) < Self.epsilon)
        #expect(abs(onlyMetrics.baselineY - mixedMetrics.baselineY) < Self.epsilon)
        #expect(abs(latinTextY - mixedTextY) < Self.epsilon)
    }
}
#endif
