import Foundation
import Markdown

/// 表格列对齐方式
public enum MarkdownColumnAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

/// 列表项：checkbox 为 nil 表示普通项，true/false 表示任务列表的勾选状态
public struct MarkdownListItem: Equatable, Sendable {
    public var checkbox: Bool?
    public var blocks: [MarkdownBlock]

    public init(checkbox: Bool? = nil, blocks: [MarkdownBlock]) {
        self.checkbox = checkbox
        self.blocks = blocks
    }
}

/// Markdown 块级结构，行内样式（加粗、代码、链接等）保留在 AttributedString 中
public indirect enum MarkdownBlock: Equatable, Sendable {
    case paragraph(AttributedString)
    case heading(level: Int, AttributedString)
    case image(alt: String, url: URL)
    case codeBlock(language: String?, code: String)
    case blockQuote([MarkdownBlock])
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    case table(alignments: [MarkdownColumnAlignment], header: [AttributedString], rows: [[AttributedString]])
    case thematicBreak
}

/// 基于 swift-markdown（cmark-gfm：表格、删除线、任务列表、自动链接）的块级解析；
/// 行内样式转成 Foundation 的 inlinePresentationIntent / link 属性，供 SwiftUI Text 直接渲染
public enum MarkdownDocument {
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        // 关闭智能标点：正文里的 --flag、直引号要原样保留
        return Document(parsing: markdown, options: .disableSmartOpts).blockChildren.compactMap(block)
    }

    private static func block(_ markup: any BlockMarkup) -> MarkdownBlock? {
        switch markup {
        case let paragraph as Paragraph:
            if let image = standaloneImage(paragraph) { return image }
            return .paragraph(inline(paragraph))
        case let heading as Heading:
            return .heading(level: heading.level, inline(heading))
        case let code as CodeBlock:
            var text = code.code
            while text.hasSuffix("\n") { text.removeLast() }
            return .codeBlock(language: code.language.flatMap { $0.isEmpty ? nil : $0 }, code: text)
        case let quote as BlockQuote:
            return .blockQuote(quote.blockChildren.compactMap(block))
        case let list as OrderedList:
            return .list(ordered: true, start: Int(list.startIndex), items: list.listItems.map(listItem))
        case let list as UnorderedList:
            return .list(ordered: false, start: 1, items: list.listItems.map(listItem))
        case let table as Table:
            return tableBlock(table)
        case is ThematicBreak:
            return .thematicBreak
        case let html as HTMLBlock:
            let raw = html.rawHTML.trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.isEmpty ? nil : .paragraph(AttributedString(raw))
        default:
            // 其余块（如指令块）退化为纯文本段落
            let text = markup.format().trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : .paragraph(AttributedString(text))
        }
    }

    private static func listItem(_ item: ListItem) -> MarkdownListItem {
        let checkbox = item.checkbox.map { $0 == .checked }
        return MarkdownListItem(checkbox: checkbox, blocks: item.blockChildren.compactMap(block))
    }

    private static func tableBlock(_ table: Table) -> MarkdownBlock {
        let alignments: [MarkdownColumnAlignment] = table.columnAlignments.map {
            switch $0 {
            case .center: return .center
            case .right: return .trailing
            default: return .leading
            }
        }
        // 单元格数不足列数时补齐空单元格
        func cells(_ row: some Sequence<Table.Cell>) -> [AttributedString] {
            var result = row.map { inline($0) }
            if result.count < alignments.count {
                result += Array(repeating: AttributedString(), count: alignments.count - result.count)
            }
            return Array(result.prefix(alignments.count))
        }
        return .table(alignments: alignments, header: cells(table.head.cells), rows: table.body.rows.map { cells($0.cells) })
    }

    /// 仅包含单张图片（可夹空白）的段落提取为独立图片块
    private static func standaloneImage(_ paragraph: Paragraph) -> MarkdownBlock? {
        var image: Image?
        for child in paragraph.inlineChildren {
            if let found = child as? Image {
                guard image == nil else { return nil }
                image = found
            } else if !child.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }
        guard let image, let source = image.source, let url = resolvedURL(source) else { return nil }
        return .image(alt: image.plainText.trimmingCharacters(in: .whitespacesAndNewlines), url: url)
    }

    /// 本地相对/绝对路径（可含 ~）统一规范化为 file:// URL
    private static func resolvedURL(_ source: String) -> URL? {
        if let url = URL(string: source), url.scheme != nil { return url }
        return URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
    }

    private static func inline(_ container: some InlineContainer) -> AttributedString {
        var result = AttributedString()
        for child in container.inlineChildren {
            append(child, intent: [], link: nil, to: &result)
        }
        return result
    }

    private static func inline(_ cell: Table.Cell) -> AttributedString {
        var result = AttributedString()
        for child in cell.inlineChildren {
            append(child, intent: [], link: nil, to: &result)
        }
        return result
    }

    /// 裸网址识别（swift-markdown 未启用 cmark-gfm 的 autolink 扩展）
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// 与 GFM autolink 一致，只识别 http(s):// 与 www. 开头的网址
    private static func appendAutolinked(_ string: String, styled: (String, InlinePresentationIntent) -> AttributedString, to result: inout AttributedString) {
        let ns = string as NSString
        var cursor = 0
        for match in linkDetector?.matches(in: string, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let raw = ns.substring(with: match.range)
            let lower = raw.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("www."),
                  let url = match.url else { continue }
            result += styled(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), [])
            var piece = styled(raw, [])
            piece.link = url
            result += piece
            cursor = match.range.location + match.range.length
        }
        result += styled(ns.substring(from: cursor), [])
    }

    private static func append(_ markup: any InlineMarkup, intent: InlinePresentationIntent, link: URL?, to result: inout AttributedString) {
        func styled(_ text: String, _ extra: InlinePresentationIntent = []) -> AttributedString {
            var piece = AttributedString(text)
            let combined = intent.union(extra)
            if !combined.isEmpty { piece.inlinePresentationIntent = combined }
            if let link { piece.link = link }
            return piece
        }
        func children(_ parent: any InlineMarkup, _ extra: InlinePresentationIntent = [], link nested: URL? = nil) {
            for case let child as any InlineMarkup in parent.children {
                append(child, intent: intent.union(extra), link: nested ?? link, to: &result)
            }
        }
        switch markup {
        case let text as Text:
            if link == nil {
                appendAutolinked(text.string, styled: styled, to: &result)
            } else {
                result += styled(text.string)
            }
        case let code as InlineCode:
            result += styled(code.code, .code)
        case is Emphasis:
            children(markup, .emphasized)
        case is Strong:
            children(markup, .stronglyEmphasized)
        case is Strikethrough:
            children(markup, .strikethrough)
        case let linkNode as Link:
            children(markup, link: linkNode.destination.flatMap(URL.init(string:)))
        case let image as Image:
            // 段落中夹杂的图片保留 alt 文本并标记图片地址
            var piece = styled(image.plainText)
            piece.imageURL = image.source.flatMap(resolvedURL)
            result += piece
        // 软换行按换行展示：agent 习惯逐行输出，合并成一行会丢失排版
        case is SoftBreak, is LineBreak:
            result += styled("\n")
        case let html as InlineHTML:
            result += styled(html.rawHTML)
        default:
            result += styled(markup.plainText)
        }
    }
}
