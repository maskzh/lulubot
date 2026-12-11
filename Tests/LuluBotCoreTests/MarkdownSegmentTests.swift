import Foundation
import Testing
@testable import LuluBotCore

@Suite("回复正文分段")
struct MarkdownSegmentTests {
    @Test("没有图片时整段原样保留")
    func textOnlyIsOneSegment() {
        let markdown = "# 标题\n\n正文 **加粗**\n\n- 一\n- 二"
        #expect(MarkdownDocument.segments(markdown) == [.markdown(markdown)])
    }

    @Test("独占一段的图片单独成段，前后文字各成一段")
    func standaloneImageSplitsText() {
        let markdown = "前文\n\n![截图](/tmp/a.png)\n\n后文 `code`"
        #expect(MarkdownDocument.segments(markdown) == [
            .markdown("前文"),
            .image(alt: "截图", url: URL(fileURLWithPath: "/tmp/a.png")),
            .markdown("后文 `code`"),
        ])
    }

    @Test("段落里夹在文字中的图片不拆出")
    func inlineImageStaysInText() {
        let markdown = "看这张 ![图](/tmp/a.png) 就知道"
        #expect(MarkdownDocument.segments(markdown) == [.markdown(markdown)])
    }

    @Test("连续图片各自成段，中文与表情不影响切分位置")
    func consecutiveImagesWithMultibyteText() {
        let markdown = "你好 😀\n\n![一](/tmp/1.png)\n\n![二](~/2.png)\n\n| 列 |\n|---|\n| 值 |"
        let segments = MarkdownDocument.segments(markdown)
        #expect(segments.count == 4)
        #expect(segments[0] == .markdown("你好 😀"))
        #expect(segments[1] == .image(alt: "一", url: URL(fileURLWithPath: "/tmp/1.png")))
        #expect(segments[2] == .image(alt: "二", url: URL(fileURLWithPath: ("~/2.png" as NSString).expandingTildeInPath)))
        #expect(segments[3] == .markdown("| 列 |\n|---|\n| 值 |"))
    }

    @Test("空白正文没有分段")
    func blankHasNoSegments() {
        #expect(MarkdownDocument.segments("  \n ").isEmpty)
    }
}
