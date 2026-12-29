import Foundation
import Testing
@testable import LuluBotCore

@Suite("聊天回复正文后台分片")
struct ReplySegmentTests {
    @Test("短文快速路径：无图片且不超过预算时整段原样返回")
    func shortReplyStaysSingleSegment() {
        let markdown = "# 标题\n\n第一段\n\n- A\n- B"
        #expect(MarkdownDocument.replySegments(markdown) == [.markdown(markdown)])
    }

    @Test("长回复按顶层块边界切分为有界分片且内容无损")
    func longReplySplitsIntoBoundedChunksLosslessly() {
        let paragraphs = (1...30).map { idx in
            "第 \(idx) 段：" + String(repeating: "性能优化说明内容", count: 8)
        }
        let markdown = paragraphs.joined(separator: "\n\n")
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 600)

        #expect(segments.count > 3)
        var joined = ""
        for segment in segments {
            guard case .markdown(let chunk) = segment else {
                Issue.record("不应出现图片段")
                continue
            }
            #expect(chunk.utf8.count <= 700)
            joined += chunk + "\n"
        }
        for paragraph in paragraphs {
            #expect(joined.contains(paragraph))
        }
    }

    @Test("整篇超过预算时表格与围栏代码块各自独立成片，不腰斩也不与相邻段落合并")
    func tableAndCodeBlockBecomeStandaloneChunks() {
        let intro = "开头段落：" + String(repeating: "说明", count: 40)
        let table = "| 列A | 列B |\n|:--|--:|\n| 1 | 2 |\n| 3 | 4 |"
        let code = "```swift\nlet x = 1\nprint(x)\n```"
        let outro = "结尾段落：" + String(repeating: "总结", count: 40)
        let markdown = "\(intro)\n\n\(table)\n\n\(code)\n\n\(outro)"
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 200)
        let chunks = segments.compactMap { segment -> String? in
            if case .markdown(let chunk) = segment { return chunk }
            return nil
        }

        #expect(chunks.contains(table))
        #expect(chunks.contains(code))
        #expect(chunks.filter { $0.contains(table) }.count == 1)
        #expect(chunks.filter { $0.contains(code) }.count == 1)
        #expect(chunks.allSatisfy { !($0.contains(table) && $0 != table) })
    }

    @Test("含引用式链接定义的文档不做正文分片，仅拆分独占图片以保护跨块引用")
    func referenceLinkDefinitionsDisableTextChunking() {
        let intro = "请看 [文档][1] 的说明：" + String(repeating: "正文", count: 100)
        let outro = "补充 [资料][1]：" + String(repeating: "细节", count: 100)
        let linkDef = "[1]: https://example.com/doc"
        let textOnly = "\(intro)\n\n\(outro)\n\n\(linkDef)"
        #expect(MarkdownDocument.replySegments(textOnly, maxChunkUTF8Bytes: 200) == [.markdown(textOnly)])

        let withImage = "\(intro)\n\n![图](/tmp/a.png)\n\n\(outro)\n\n\(linkDef)"
        let segments = MarkdownDocument.replySegments(withImage, maxChunkUTF8Bytes: 200)
        #expect(segments.contains(.image(alt: "图", url: URL(fileURLWithPath: "/tmp/a.png"))))
        let textChunks = segments.filter {
            if case .markdown = $0 { return true }
            return false
        }
        #expect(textChunks.count == 2)
    }

    @Test("超长连续列表按列表项边界分片并保留原始序号与首尾项")
    func longListSplitsAtItemBoundaries() {
        let items = (1...20).map { idx in
            "\(idx). 第 \(idx) 步：" + String(repeating: "步骤说明", count: 25)
        }
        let markdown = items.joined(separator: "\n")
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 600)

        #expect(segments.count >= 4)
        var joined = ""
        for segment in segments {
            guard case .markdown(let chunk) = segment else { continue }
            joined += chunk + "\n"
        }
        #expect(joined.contains("1. 第 1 步："))
        #expect(joined.contains("20. 第 20 步："))
        if case .markdown(let second) = segments[1] {
            #expect(second.first?.isNumber == true)
        }
    }

    @Test("长回复中独占一段的图片仍单独成段，前后正文正常分片")
    func standaloneImagePreservedAcrossChunks() {
        let part1 = (1...10).map { "段落 \($0)：" + String(repeating: "正文", count: 40) }.joined(separator: "\n\n")
        let part2 = (11...20).map { "段落 \($0)：" + String(repeating: "后续", count: 40) }.joined(separator: "\n\n")
        let markdown = "\(part1)\n\n![架构图](/tmp/arch.png)\n\n\(part2)"
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 800)

        let imageIndices = segments.indices.filter {
            if case .image(let alt, let url) = segments[$0] {
                return alt == "架构图" && url == URL(fileURLWithPath: "/tmp/arch.png")
            }
            return false
        }
        #expect(imageIndices.count == 1)
        #expect(imageIndices[0] > 0 && imageIndices[0] < segments.count - 1)
    }

    @Test("缩进代码块与缩进围栏分片后 CodeBlock.code 内容 100% 一致")
    func indentedCodeAndFencedCodePreserveContent() {
        let indentedCode = "    [hidden]:\n    https://example.com"
        let fencedCode = "  ```python\n  def add(a, b):\n      return a + b\n  ```"
        let paragraphA = (1...8).map { "说明段落 A\($0)：" + String(repeating: "内容", count: 20) }.joined(separator: "\n\n")
        let paragraphB = (9...16).map { "说明段落 B\($0)：" + String(repeating: "细节", count: 20) }.joined(separator: "\n\n")
        let markdown = "\(paragraphA)\n\n\(indentedCode)\n\n\(paragraphB)\n\n\(fencedCode)\n\n\(paragraphA)"

        func codeBlocks(in markdown: String) -> [String] {
            MarkdownDocument.parse(markdown).compactMap { block in
                if case .codeBlock(_, let code) = block { return code }
                return nil
            }
        }

        let originalCodes = codeBlocks(in: markdown)
        #expect(originalCodes.count == 2)
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 200)
        let chunks = segments.compactMap { segment -> String? in
            if case .markdown(let chunk) = segment { return chunk }
            return nil
        }
        #expect(chunks.count > 2)
        #expect(chunks.allSatisfy { !MarkdownDocument.parse($0).isEmpty })
        #expect(chunks.flatMap { codeBlocks(in: $0) } == originalCodes)
    }

    @Test("CRLF 行尾的引用式链接定义能被检出并禁用正文分片")
    func referenceDefinitionWithCRLFDisablesChunking() {
        let intro = "请看 [文档][doc] 的说明：" + String(repeating: "正文", count: 200)
        let outro = "补充 [资料][doc]：" + String(repeating: "细节", count: 100)
        let markdown = "\(intro)\r\n\r\n\(outro)\r\n\r\n[doc]: https://example.com/doc"
        #expect(MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 200) == [.markdown(markdown)])
    }

    @Test("目的地换到下一非空行的引用式链接定义能被检出并禁用正文分片")
    func referenceDefinitionWithNextLineDestinationDisablesChunking() {
        let intro = "请看 [文档][doc] 的说明：" + String(repeating: "正文", count: 200)
        let outro = "补充：" + String(repeating: "细节", count: 100)
        let markdown = "\(intro)\n\n\(outro)\n\n[doc]:\n  https://example.com/doc"
        #expect(MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 200) == [.markdown(markdown)])
    }

    @Test("全 1. 前缀的超长有序列表分片后各片首项真实起序连续 1..8")
    func orderedListRenumbersChunksFromTrueItemNumber() throws {
        let items = (1...8).map { idx in
            "1. 第 \(idx) 项：" + String(repeating: "步骤内容", count: 40)
        }
        let markdown = items.joined(separator: "\n")
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 100)
        #expect(segments.count == 8)
        for (index, segment) in segments.enumerated() {
            guard case .markdown(let chunk) = segment else {
                Issue.record("不应出现非 markdown 分片")
                continue
            }
            let blocks = MarkdownDocument.parse(chunk)
            guard case .list(let ordered, let start, let listItems) = blocks.first else {
                Issue.record("分片 \(index) 应为有序列表：\(chunk.prefix(30))")
                continue
            }
            #expect(ordered)
            #expect(start == index + 1)
            guard case .paragraph(let text) = listItems.first?.blocks.first else {
                Issue.record("列表项应含段落")
                continue
            }
            #expect(String(text.characters).contains("第 \(index + 1) 项"))
        }
    }

    @Test("括号分隔符的缩进有序列表分片保留缩进与分隔符")
    func orderedListWithParenDelimiterKeepsIndent() throws {
        let items = (1...4).map { idx in
            "  1) 第 \(idx) 项：" + String(repeating: "步骤内容", count: 40)
        }
        let markdown = items.joined(separator: "\n")
        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 120)
        #expect(segments.count == 4)
        for (index, segment) in segments.enumerated() {
            guard case .markdown(let chunk) = segment else { continue }
            #expect(chunk.hasPrefix("  \(index + 1))"))
        }
    }

    @Test("跨行引用定义带标题时保守停分")
    func referenceDefinitionWithCrossLineTitleDisablesChunking() {
        let intro = "请看 [文档][doc] 的说明：" + String(repeating: "正文", count: 200)
        let outro = "补充：" + String(repeating: "细节", count: 100)
        let markdown = "\(intro)\n\n\(outro)\n\n[doc]:\n  https://example.org \"Title\""
        #expect(MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 200) == [.markdown(markdown)])
    }

    @Test("全 1. 的 10 项长列表含缩进代码块与子列表：第 10 项续行补齐缩进且分片前后 AST 等价")
    func orderedListTenItemsPreservesContinuationIndentation() {
        let items = (1...10).map { idx in
            "1. 第 \(idx) 项：" + String(repeating: "说明", count: 8)
                + "\n\n       代码块 \(idx)"
                + "\n\n   1. 子项 \(idx)-A"
                + "\n   1. 子项 \(idx)-B"
        }
        let markdown = items.joined(separator: "\n")

        func shape(_ blocks: [MarkdownBlock]) -> [String] {
            blocks.map { block in
                switch block {
                case .paragraph(let text): return "p:\(String(text.characters))"
                case .heading(let level, let text): return "h\(level):\(String(text.characters))"
                case .codeBlock(let language, let code): return "code:\(language ?? ""):\(code)"
                case .blockQuote(let children): return "quote:\(shape(children))"
                case .list(let ordered, let start, let listItems):
                    return "list:\(ordered):\(start):\(listItems.map { shape($0.blocks) })"
                case .table: return "table"
                case .image(let alt, let url): return "img:\(alt):\(url)"
                case .thematicBreak: return "hr"
                }
            }
        }

        guard case .list(true, let originalStart, let originalItems) = MarkdownDocument.parse(markdown).first else {
            Issue.record("原始列表应解析为单个顶层有序列表")
            return
        }
        #expect(originalStart == 1)
        #expect(originalItems.count == 10)
        let originalShapes = originalItems.map { shape($0.blocks) }
        #expect(originalShapes.allSatisfy { shapes in
            shapes.contains { $0.hasPrefix("code:") } && shapes.contains { $0.hasPrefix("list:") }
        })

        let segments = MarkdownDocument.replySegments(markdown, maxChunkUTF8Bytes: 80)
        #expect(segments.count == 10)
        for (index, segment) in segments.enumerated() {
            guard case .markdown(let chunk) = segment,
                  case .list(true, let chunkStart, let chunkItems) = MarkdownDocument.parse(chunk).first,
                  let item = chunkItems.first else {
                Issue.record("分片 \(index) 应解析为有序列表项")
                continue
            }
            #expect(chunkStart == index + 1)
            #expect(chunkItems.count == 1)
            #expect(shape(item.blocks) == originalShapes[index])
        }
    }
}
