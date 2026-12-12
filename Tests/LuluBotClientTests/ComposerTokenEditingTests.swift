#if os(macOS)
import AppKit
import LuluBotClient
import LuluBotCore
import Testing

/// 输入框胶囊是单字符附件：标签后紧跟文字（不再有空格）时，删除与光标仍按整块处理
@Suite("输入框胶囊紧贴文字：整块删除与光标")
@MainActor
struct ComposerTokenEditingTests {
    private final class TokenAttachment: NSTextAttachment {
        let token: InlineToken
        init(token: InlineToken) {
            self.token = token
            super.init(data: nil, ofType: nil)
        }
        required init?(coder: NSCoder) { nil }
    }

    private let token = InlineToken(kind: .memory, title: "记忆", symbol: "brain", referenceName: "记忆")

    private func makeTextView() -> NSTextView {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 40))
        let built = ComposerAttributedTextCodec.build(
            from: [.text("请"), .token(token), .text("看")],
            baseAttributes: [.font: NSFont.systemFont(ofSize: 13)]
        ) { token, attrs in
            let result = NSMutableAttributedString(attachment: TokenAttachment(token: token))
            result.addAttributes(attrs, range: NSRange(location: 0, length: result.length))
            return result
        }
        textView.textStorage?.setAttributedString(built)
        return textView
    }

    private func segments(_ textView: NSTextView) -> [MessageSegment] {
        ComposerAttributedTextCodec.extractSegments(from: textView.attributedString()) { ($0 as? TokenAttachment)?.token }
    }

    @Test("光标在标签后、紧贴文字前时 Backspace 整块删掉标签，两侧文字不受影响")
    func backspaceDeletesWholeToken() {
        let textView = makeTextView()
        #expect(segments(textView) == [.text("请"), .token(token), .text("看")])
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        textView.deleteBackward(nil)
        #expect(segments(textView) == [.text("请看")])
        #expect(textView.selectedRange() == NSRange(location: 1, length: 0))
    }

    @Test("左右方向键把标签当作一个字符跨过，光标能停在标签前后")
    func arrowKeysStepOverToken() {
        let textView = makeTextView()
        textView.setSelectedRange(NSRange(location: 3, length: 0))
        textView.moveLeft(nil)
        #expect(textView.selectedRange().location == 2)
        textView.moveLeft(nil)
        #expect(textView.selectedRange().location == 1)
        textView.moveRight(nil)
        #expect(textView.selectedRange().location == 2)
    }
}
#endif
