// 仅 App 使用，Linux 不可用
#if canImport(Darwin)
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

/// 回复正文的一段：Markdown 原文或独占一段的图片
public enum MarkdownSegment: Equatable, Sendable {
    case markdown(String)
    case image(alt: String, url: URL)
}

/// 基于 swift-markdown（cmark-gfm：表格、删除线、任务列表、自动链接）的块级解析；
/// 行内样式转成 Foundation 的 inlinePresentationIntent / link 属性，供 SwiftUI Text 直接渲染
public enum MarkdownDocument {
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        // 关闭智能标点：正文里的 --flag、直引号要原样保留
        return Document(parsing: markdown, options: .disableSmartOpts).blockChildren.compactMap(block)
    }

    /// 回复正文的渲染分段：独占一段的图片单独成段，其余相邻块按原文合并成一段 Markdown（交给原生 Markdown 视图整段排版）
    public static func segments(_ markdown: String) -> [MarkdownSegment] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let document = Document(parsing: markdown, options: .disableSmartOpts)
        let utf8 = Array(markdown.utf8)
        // 每行首字节在 UTF-8 中的偏移（SourceLocation 的行列都从 1 开始，列按 UTF-8 字节计）
        var lineStarts = [0]
        for (index, byte) in utf8.enumerated() where byte == UInt8(ascii: "\n") {
            lineStarts.append(index + 1)
        }
        func offset(_ location: SourceLocation) -> Int {
            let line = min(max(location.line - 1, 0), lineStarts.count - 1)
            return min(lineStarts[line] + location.column - 1, utf8.count)
        }
        func text(from start: Int, to end: Int) -> String? {
            guard start < end else { return nil }
            let slice = String(decoding: utf8[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return slice.isEmpty ? nil : slice
        }

        var segments: [MarkdownSegment] = []
        var textStart = 0
        for child in document.blockChildren {
            guard let paragraph = child as? Paragraph,
                  case .image(let alt, let url) = standaloneImage(paragraph),
                  let range = paragraph.range else { continue }
            let start = offset(range.lowerBound)
            if let pending = text(from: textStart, to: start) {
                segments.append(.markdown(pending))
            }
            segments.append(.image(alt: alt, url: url))
            textStart = offset(range.upperBound)
        }
        if let tail = text(from: textStart, to: utf8.count) {
            segments.append(.markdown(tail))
        }
        return segments
    }

    /// 纯文本预览（列表副标题等单行摘要）：去掉 Markdown 标记，各块按空格连成一行
    public static func plainPreview(_ markdown: String) -> String {
        func texts(_ blocks: [MarkdownBlock]) -> [String] {
            blocks.flatMap { block -> [String] in
                switch block {
                case .paragraph(let text), .heading(_, let text): return [String(text.characters)]
                case .image(let alt, _): return [alt]
                case .codeBlock(_, let code): return [code]
                case .blockQuote(let children): return texts(children)
                case .list(_, _, let items): return items.flatMap { texts($0.blocks) }
                case .table(_, let header, let rows): return (header + rows.flatMap { $0 }).map { String($0.characters) }
                case .thematicBreak: return []
                }
            }
        }
        return texts(parse(markdown))
            .joined(separator: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// 从已解析的 Markdown 块中收集所有已标注为本地文件链接的规范化 URL
    public static func linkedLocalFileURLs(in blocks: [MarkdownBlock]) -> Set<URL> {
        var urls = Set<URL>()
        func collect(from text: AttributedString) {
            for run in text.runs {
                if let link = run.link, link.isFileURL {
                    urls.insert(link.standardizedFileURL)
                }
            }
        }
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(_, let text):
                collect(from: text)
            case .blockQuote(let children):
                urls.formUnion(linkedLocalFileURLs(in: children))
            case .list(_, _, let items):
                for item in items {
                    urls.formUnion(linkedLocalFileURLs(in: item.blocks))
                }
            case .table(_, let header, let rows):
                for cell in header { collect(from: cell) }
                for row in rows {
                    for cell in row { collect(from: cell) }
                }
            case .image, .codeBlock, .thematicBreak:
                break
            }
        }
        return urls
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
                result += TextEntityDetector.annotate(text.string) { piece in
                    if !intent.isEmpty { piece.inlinePresentationIntent = intent }
                }
            } else {
                result += styled(text.string)
            }
        case let code as InlineCode:
            var piece = styled(code.code, .code)
            if link == nil, let detectedURL = TextEntityDetector.detectStandaloneURL(in: code.code) {
                piece.link = detectedURL
            }
            result += piece
        case is Emphasis:
            children(markup, .emphasized)
        case is Strong:
            children(markup, .stronglyEmphasized)
        case is Strikethrough:
            children(markup, .strikethrough)
        case let linkNode as Link:
            children(markup, link: linkNode.destination.flatMap(TextEntityDetector.normalizeLinkDestination))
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
#endif
