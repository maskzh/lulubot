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
    /// Markdown 文件分片预览时的单块 UTF-8 字节预算上限（控制单次 CoreText 排版耗时在毫秒级，避免长文档卡死主线程）
    public static let defaultPreviewChunkUTF8Bytes = 4 * 1024

    public static func parse(_ markdown: String, homeDirectory: String? = nil) -> [MarkdownBlock] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        // 关闭智能标点：正文里的 --flag、直引号要原样保留
        return Document(parsing: markdown, options: .disableSmartOpts).blockChildren.compactMap {
            block($0, homeDirectory: homeDirectory)
        }
    }

    /// 回复正文的渲染分段：独占一段的图片单独成段，其余相邻块按原文合并成一段 Markdown（交给原生 Markdown 视图整段排版）
    public static func segments(_ markdown: String, homeDirectory: String? = nil) -> [MarkdownSegment] {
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
                  case .image(let alt, let url) = standaloneImage(paragraph, homeDirectory: homeDirectory),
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

    /// 文件预览专用分段：除拆分独占一段的图片外，还按块级边界（及超长列表的列表项边界）将长文档切成有界分片，
    /// 配合 LazyVStack 按需排版，避免数百 KB 长 Markdown 在单次 CoreText 布局中阻塞主线程。
    public static func previewSegments(
        _ markdown: String,
        homeDirectory: String? = nil,
        maxChunkUTF8Bytes: Int = defaultPreviewChunkUTF8Bytes
    ) -> [MarkdownSegment] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let budget = max(1, maxChunkUTF8Bytes)
        let document = Document(parsing: markdown, options: .disableSmartOpts)
        let utf8 = Array(markdown.utf8)
        var lineStarts = [0]
        for (index, byte) in utf8.enumerated() where byte == UInt8(ascii: "\n") {
            lineStarts.append(index + 1)
        }
        func offset(_ location: SourceLocation) -> Int {
            let line = min(max(location.line - 1, 0), lineStarts.count - 1)
            return min(lineStarts[line] + location.column - 1, utf8.count)
        }
        func sliceText(from start: Int, to end: Int) -> String? {
            guard start < end else { return nil }
            let slice = String(decoding: utf8[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return slice.isEmpty ? nil : slice
        }

        enum Unit {
            case text(start: Int, end: Int)
            case image(alt: String, url: URL)
        }

        let topBlocks = Array(document.blockChildren)
        let blockStarts: [Int?] = topBlocks.map { $0.range.map { offset($0.lowerBound) } }
        var units: [Unit] = []

        for (index, child) in topBlocks.enumerated() {
            if let paragraph = child as? Paragraph,
               case .image(let alt, let url) = standaloneImage(paragraph, homeDirectory: homeDirectory) {
                units.append(.image(alt: alt, url: url))
                continue
            }
            guard let blockStart = blockStarts[index] else { continue }
            var blockEnd = utf8.count
            for nextIdx in (index + 1)..<topBlocks.count {
                if let nextStart = blockStarts[nextIdx] {
                    blockEnd = nextStart
                    break
                }
            }
            guard blockStart < blockEnd else { continue }

            // 超长连续列表按顶层 ListItem 边界展开，保留原始前缀（- / 1. / 2.），防止单块几十上百 KB 拖慢 CoreText
            if (blockEnd - blockStart) > budget {
                let listItems: [ListItem]?
                if let unordered = child as? UnorderedList {
                    listItems = Array(unordered.listItems)
                } else if let ordered = child as? OrderedList {
                    listItems = Array(ordered.listItems)
                } else {
                    listItems = nil
                }
                if let listItems, listItems.count > 1 {
                    let itemStarts = listItems.enumerated().map { idx, item -> Int in
                        if idx == 0 { return blockStart }
                        return item.range.map { max(blockStart, min(offset($0.lowerBound), blockEnd)) } ?? blockStart
                    }
                    for itemIdx in 0..<itemStarts.count {
                        let s = itemStarts[itemIdx]
                        let e = itemIdx + 1 < itemStarts.count ? itemStarts[itemIdx + 1] : blockEnd
                        if s < e {
                            units.append(.text(start: s, end: e))
                        }
                    }
                    continue
                }
            }

            units.append(.text(start: blockStart, end: blockEnd))
        }

        var result: [MarkdownSegment] = []
        var chunkStart: Int?
        var chunkEnd = 0

        func flushChunk() {
            guard let start = chunkStart else { return }
            if let text = sliceText(from: start, to: chunkEnd) {
                result.append(.markdown(text))
            }
            chunkStart = nil
            chunkEnd = 0
        }

        for unit in units {
            switch unit {
            case .image(let alt, let url):
                flushChunk()
                result.append(.image(alt: alt, url: url))
            case .text(let start, let end):
                if let currentStart = chunkStart {
                    // 若前后文本不连续（中间有跳过块）或合并后超过预算，先落盘当前分片
                    if start != chunkEnd || (end - currentStart) > budget {
                        flushChunk()
                        chunkStart = start
                        chunkEnd = end
                    } else {
                        chunkEnd = end
                    }
                } else {
                    chunkStart = start
                    chunkEnd = end
                }
            }
        }
        flushChunk()
        return result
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

    private static func block(_ markup: any BlockMarkup, homeDirectory: String?) -> MarkdownBlock? {
        switch markup {
        case let paragraph as Paragraph:
            if let image = standaloneImage(paragraph, homeDirectory: homeDirectory) { return image }
            return .paragraph(inline(paragraph, homeDirectory: homeDirectory))
        case let heading as Heading:
            return .heading(level: heading.level, inline(heading, homeDirectory: homeDirectory))
        case let code as CodeBlock:
            var text = code.code
            while text.hasSuffix("\n") { text.removeLast() }
            return .codeBlock(language: code.language.flatMap { $0.isEmpty ? nil : $0 }, code: text)
        case let quote as BlockQuote:
            return .blockQuote(quote.blockChildren.compactMap { block($0, homeDirectory: homeDirectory) })
        case let list as OrderedList:
            return .list(ordered: true, start: Int(list.startIndex), items: list.listItems.map { listItem($0, homeDirectory: homeDirectory) })
        case let list as UnorderedList:
            return .list(ordered: false, start: 1, items: list.listItems.map { listItem($0, homeDirectory: homeDirectory) })
        case let table as Table:
            return tableBlock(table, homeDirectory: homeDirectory)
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

    private static func listItem(_ item: ListItem, homeDirectory: String?) -> MarkdownListItem {
        let checkbox = item.checkbox.map { $0 == .checked }
        return MarkdownListItem(checkbox: checkbox, blocks: item.blockChildren.compactMap { block($0, homeDirectory: homeDirectory) })
    }

    private static func tableBlock(_ table: Table, homeDirectory: String?) -> MarkdownBlock {
        let alignments: [MarkdownColumnAlignment] = table.columnAlignments.map {
            switch $0 {
            case .center: return .center
            case .right: return .trailing
            default: return .leading
            }
        }
        // 单元格数不足列数时补齐空单元格
        func cells(_ row: some Sequence<Table.Cell>) -> [AttributedString] {
            var result = row.map { inline($0, homeDirectory: homeDirectory) }
            if result.count < alignments.count {
                result += Array(repeating: AttributedString(), count: alignments.count - result.count)
            }
            return Array(result.prefix(alignments.count))
        }
        return .table(alignments: alignments, header: cells(table.head.cells), rows: table.body.rows.map { cells($0.cells) })
    }

    /// 仅包含单张图片（可夹空白）的段落提取为独立图片块
    private static func standaloneImage(_ paragraph: Paragraph, homeDirectory: String?) -> MarkdownBlock? {
        var image: Image?
        for child in paragraph.inlineChildren {
            if let found = child as? Image {
                guard image == nil else { return nil }
                image = found
            } else if !child.plainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }
        guard let image, let source = image.source, let url = resolvedURL(source, homeDirectory: homeDirectory) else { return nil }
        return .image(alt: image.plainText.trimmingCharacters(in: .whitespacesAndNewlines), url: url)
    }

    /// 本地相对/绝对路径（可含 ~）统一规范化为 file:// URL
    private static func resolvedURL(_ source: String, homeDirectory: String?) -> URL? {
        if let url = URL(string: source), url.scheme != nil { return url }
        return URL(fileURLWithPath: TextEntityDetector.expandTildePath(source, homeDirectory: homeDirectory))
    }

    private static func inline(_ container: some InlineContainer, homeDirectory: String?) -> AttributedString {
        var result = AttributedString()
        for child in container.inlineChildren {
            append(child, intent: [], link: nil, homeDirectory: homeDirectory, to: &result)
        }
        return result
    }

    private static func inline(_ cell: Table.Cell, homeDirectory: String?) -> AttributedString {
        var result = AttributedString()
        for child in cell.inlineChildren {
            append(child, intent: [], link: nil, homeDirectory: homeDirectory, to: &result)
        }
        return result
    }

    private static func append(
        _ markup: any InlineMarkup,
        intent: InlinePresentationIntent,
        link: URL?,
        homeDirectory: String?,
        to result: inout AttributedString
    ) {
        func styled(_ text: String, _ extra: InlinePresentationIntent = []) -> AttributedString {
            var piece = AttributedString(text)
            let combined = intent.union(extra)
            if !combined.isEmpty { piece.inlinePresentationIntent = combined }
            if let link { piece.link = link }
            return piece
        }
        func children(_ parent: any InlineMarkup, _ extra: InlinePresentationIntent = [], link nested: URL? = nil) {
            for case let child as any InlineMarkup in parent.children {
                append(child, intent: intent.union(extra), link: nested ?? link, homeDirectory: homeDirectory, to: &result)
            }
        }
        switch markup {
        case let text as Text:
            if link == nil {
                result += TextEntityDetector.annotate(text.string, homeDirectory: homeDirectory) { piece in
                    if !intent.isEmpty { piece.inlinePresentationIntent = intent }
                }
            } else {
                result += styled(text.string)
            }
        case let code as InlineCode:
            var piece = styled(code.code, .code)
            if link == nil, let detectedURL = TextEntityDetector.detectStandaloneURL(in: code.code, homeDirectory: homeDirectory) {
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
            children(markup, link: linkNode.destination.flatMap { TextEntityDetector.normalizeLinkDestination($0, homeDirectory: homeDirectory) })
        case let image as Image:
            // 段落中夹杂的图片保留 alt 文本并标记图片地址
            var piece = styled(image.plainText)
            piece.imageURL = image.source.flatMap { resolvedURL($0, homeDirectory: homeDirectory) }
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
