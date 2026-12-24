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

    @Test("预览分片：短文档保持单段不拆碎")
    func previewSegmentsKeepShortDocumentIntact() {
        let markdown = "# 标题\n\n第一段\n\n- A\n- B"
        #expect(MarkdownDocument.previewSegments(markdown, maxChunkUTF8Bytes: 4096) == [.markdown(markdown)])
    }

    @Test("预览分片：超长连续无序列表按列表项边界切分且不丢内容")
    func previewSegmentsSplitHugeUnorderedListLosslessly() {
        let items = (1...60).map { idx in
            "- 第 \(idx) 条决策记录：" + String(repeating: "详情内容", count: 30)
        }
        let markdown = "## 5. 关键决策\n\n" + items.joined(separator: "\n")
        let segments = MarkdownDocument.previewSegments(markdown, maxChunkUTF8Bytes: 1024)

        #expect(segments.count > 5)
        var joined = ""
        for seg in segments {
            guard case .markdown(let chunk) = seg else {
                Issue.record("不应出现图片段")
                continue
            }
            // 每片不超过预算太多（单条本身小于预算时应严格受控）
            #expect(chunk.utf8.count <= 1400)
            joined += chunk + "\n"
        }
        for idx in 1...60 {
            #expect(joined.contains("- 第 \(idx) 条决策记录："))
        }
    }

    @Test("预览分片：超长有序列表切分后保留原始序号且不丢首尾项")
    func previewSegmentsSplitHugeOrderedListPreservingNumbers() {
        let items = (1...20).map { idx in
            "\(idx). 第 \(idx) 步：" + String(repeating: "步骤说明", count: 25)
        }
        let markdown = items.joined(separator: "\n")
        let segments = MarkdownDocument.previewSegments(markdown, maxChunkUTF8Bytes: 600)

        #expect(segments.count >= 4)
        var joined = ""
        for seg in segments {
            guard case .markdown(let chunk) = seg else { continue }
            joined += chunk + "\n"
        }
        #expect(joined.contains("1. 第 1 步："))
        #expect(joined.contains("20. 第 20 步："))
        // 后续分片首行应以真实序号开头而非被截断成残行
        if case .markdown(let second) = segments[1] {
            #expect(second.first?.isNumber == true)
        }
    }

    @Test("预览分片：混排独立图片时仍正确拆出图片段")
    func previewSegmentsPreserveStandaloneImages() {
        let part1 = (1...10).map { "段落 \($0)：" + String(repeating: "正文", count: 40) }.joined(separator: "\n\n")
        let part2 = (11...20).map { "段落 \($0)：" + String(repeating: "后续", count: 40) }.joined(separator: "\n\n")
        let markdown = "\(part1)\n\n![架构图](/tmp/arch.png)\n\n\(part2)"
        let segments = MarkdownDocument.previewSegments(markdown, maxChunkUTF8Bytes: 800)

        let imageIndices = segments.indices.filter {
            if case .image(let alt, let url) = segments[$0] {
                return alt == "架构图" && url == URL(fileURLWithPath: "/tmp/arch.png")
            }
            return false
        }
        #expect(imageIndices.count == 1)
        #expect(imageIndices[0] > 0 && imageIndices[0] < segments.count - 1)
    }
}
