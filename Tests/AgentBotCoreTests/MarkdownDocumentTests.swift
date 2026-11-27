import Foundation
import Testing
@testable import AgentBotCore

@Suite("Markdown 块级解析")
struct MarkdownDocumentTests {
    private func plain(_ text: AttributedString) -> String {
        String(text.characters)
    }

    @Test("标题、段落与分隔线")
    func headingParagraphAndRule() {
        let blocks = MarkdownDocument.parse("# 标题\n\n正文 **加粗**\n\n---\n\n结尾")
        guard blocks.count == 4,
              case .heading(let level, let title) = blocks[0],
              case .paragraph(let body) = blocks[1],
              case .thematicBreak = blocks[2],
              case .paragraph(let tail) = blocks[3] else {
            Issue.record("结构不符：\(blocks)")
            return
        }
        #expect(level == 1)
        #expect(plain(title) == "标题")
        #expect(plain(body) == "正文 加粗")
        #expect(plain(tail) == "结尾")
    }

    @Test("软换行保留为换行，便于 agent 逐行输出")
    func softBreakBecomesNewline() {
        let blocks = MarkdownDocument.parse("第一行\n第二行")
        guard case .paragraph(let text) = blocks.first else {
            Issue.record("应为段落")
            return
        }
        #expect(plain(text) == "第一行\n第二行")
    }

    @Test("代码块保留语言与原文，去掉末尾换行")
    func codeBlock() {
        let blocks = MarkdownDocument.parse("```swift\nlet x = 1\nprint(x)\n```")
        guard case .codeBlock(let language, let code) = blocks.first else {
            Issue.record("应为代码块")
            return
        }
        #expect(language == "swift")
        #expect(code == "let x = 1\nprint(x)")
    }

    @Test("嵌套列表、有序起始序号与任务列表")
    func nestedAndTaskLists() {
        let blocks = MarkdownDocument.parse("- a\n- b\n  1. nested\n- [x] done\n- [ ] todo")
        guard case .list(let ordered, _, let items) = blocks.first else {
            Issue.record("应为列表")
            return
        }
        #expect(!ordered)
        #expect(items.count == 4)
        #expect(items[0].checkbox == nil)
        guard items[1].blocks.count == 2, case .list(true, let start, let nested) = items[1].blocks[1] else {
            Issue.record("第二项应含嵌套有序列表")
            return
        }
        #expect(start == 1)
        #expect(nested.count == 1)
        #expect(items[2].checkbox == true)
        #expect(items[3].checkbox == false)
        guard case .paragraph(let todo) = items[3].blocks.first else {
            Issue.record("任务项应含段落")
            return
        }
        #expect(plain(todo) == "todo")
    }

    @Test("有序列表保留起始序号")
    func orderedStart() {
        guard case .list(true, let start, let items) = MarkdownDocument.parse("3. a\n4. b").first else {
            Issue.record("应为有序列表")
            return
        }
        #expect(start == 3)
        #expect(items.count == 2)
    }

    @Test("引用块包含子块")
    func blockQuote() {
        let blocks = MarkdownDocument.parse("> 引用\n>\n> 第二段")
        guard case .blockQuote(let children) = blocks.first else {
            Issue.record("应为引用块")
            return
        }
        #expect(children.count == 2)
    }

    @Test("表格保留列对齐、表头与行")
    func table() {
        let blocks = MarkdownDocument.parse("| A | B |\n|:--|--:|\n| 1 | 2 |\n| 3 |  |")
        guard case .table(let alignments, let header, let rows) = blocks.first else {
            Issue.record("应为表格")
            return
        }
        #expect(alignments == [.leading, .trailing])
        #expect(header.map(plain) == ["A", "B"])
        #expect(rows.count == 2)
        #expect(rows[0].map(plain) == ["1", "2"])
        // 空单元格补齐到列数
        #expect(rows[1].count == 2)
    }

    @Test("纯文本与空字符串")
    func plainText() {
        #expect(MarkdownDocument.parse("").isEmpty)
        guard case .paragraph(let text) = MarkdownDocument.parse("hello").first else {
            Issue.record("应为段落")
            return
        }
        #expect(plain(text) == "hello")
    }
}
