#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import Litext
import Testing

/// 已发送气泡改用原生文本 + 行内胶囊附件：胶囊与文字同排，不撑高行、不把后文挤到下一行
@Suite("用户气泡原生排版：胶囊与文字同排")
@MainActor
struct TranscriptInlineTextLayoutTests {
    /// 足够放下一整句的排版宽度
    private static let wideWidth: CGFloat = 600
    /// 迫使长句折成多行的排版宽度
    private static let narrowWidth: CGFloat = 220

    private let token = InlineToken(kind: .file, title: "report.md", symbol: "doc", openPathOrURL: "/tmp/report.md")

    private func layout(_ segments: [MessageSegment], width: CGFloat = wideWidth) -> TextLabel.Layout {
        TranscriptInlineTextView.makeLayout(.init(segments: segments, chatFontSize: .medium), width: width)
    }

    private func lineIndex(ofCharacterAt index: Int, in layout: TextLabel.Layout) -> Int? {
        layout.layoutLines.first { NSLocationInRange(index, $0.stringRange) }?.index
    }

    @Test("带标签那一行的高度等于纯文字行高")
    func pillLineHeightEqualsTextLine() throws {
        let plain = layout([.text("请帮我看看里面的内容")])
        let withPill = layout([.text("请帮我看看"), .token(token), .text("里面的内容")])
        let plainLine = try #require(plain.layoutLines.first)
        let pillLine = try #require(withPill.layoutLines.first)
        #expect(plain.layoutLines.count == 1)
        #expect(withPill.layoutLines.count == 1)
        #expect(abs(pillLine.rect.height - plainLine.rect.height) < 0.001)
    }

    @Test("标签后的第一个字符与标签在同一行，不整段换行")
    func textAfterPillStaysOnSameLine() throws {
        let segments: [MessageSegment] = [.text("请帮我看看"), .token(token), .text("里面的内容")]
        let layout = layout(segments)
        let attachmentIndex = ("请帮我看看" as NSString).length
        let tokenLine = try #require(lineIndex(ofCharacterAt: attachmentIndex, in: layout))
        #expect(lineIndex(ofCharacterAt: attachmentIndex + 1, in: layout) == tokenLine)
    }

    @Test("折行时带标签的行与纯文字行行距一致")
    func wrappedLinesKeepEvenPitch() {
        let long = String(repeating: "很长的中文句子", count: 6)
        let layout = layout([.text(long), .token(token), .text(long)], width: Self.narrowWidth)
        let lines = layout.layoutLines
        #expect(lines.count >= 3)
        let heights = Set(lines.map { ($0.rect.height * 1000).rounded() })
        #expect(heights.count == 1, "各行高度应一致：\(lines.map(\.rect.height))")
        let pitches = zip(lines, lines.dropFirst()).map { ($0.baselineOrigin.y - $1.baselineOrigin.y) * 1000 }
        #expect(Set(pitches.map { $0.rounded() }).count == 1, "各行基线间距应一致")
    }

    @Test("测量结果按内容、字号与宽度缓存，重复测量不重新排版")
    func sizeIsCached() {
        let configuration = TranscriptInlineTextView.Configuration(segments: [.text("缓存"), .token(token)], chatFontSize: .medium)
        let first = TranscriptInlineTextView.size(for: configuration, width: Self.wideWidth)
        let missesAfterFirst = TranscriptInlineTextView.sizeCacheMissCount
        let second = TranscriptInlineTextView.size(for: configuration, width: Self.wideWidth)
        #expect(first == second)
        #expect(TranscriptInlineTextView.sizeCacheMissCount == missesAfterFirst)
    }
}
#endif
