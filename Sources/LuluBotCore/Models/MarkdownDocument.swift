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
    /// 聊天长回复后台预编译分片的单块 UTF-8 字节软预算（约 1.5 KiB，控制单段原生 Markdown 排版耗时，避免长回复滚动掉帧）
    public static let defaultReplyChunkUTF8Bytes = 1536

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
        chunkedSegments(
            markdown,
            homeDirectory: homeDirectory,
            maxChunkUTF8Bytes: maxChunkUTF8Bytes,
            isolatesTablesAndCodeBlocks: false
        )
    }

    /// 聊天回复正文的后台预编译分片：短文零解析整段返回；长文按顶层块边界切分（超长列表按列表项、表格与围栏代码块强制独立成片），
    /// 控制单段排版与单帧绘制耗时；含引用式链接定义的文档仅拆分独占图片，避免跨片引用失效。
    public static func replySegments(
        _ markdown: String,
        homeDirectory: String? = nil,
        maxChunkUTF8Bytes: Int = defaultReplyChunkUTF8Bytes
    ) -> [MarkdownSegment] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let budget = max(1, maxChunkUTF8Bytes)
        // 短文快速路径：不含图片语法且整篇不超过预算时直接整段返回，零解析开销且原行为完全一致
        if markdown.utf8.count <= budget, !markdown.contains("![") {
            return [.markdown(markdown)]
        }
        // 引用式链接定义会因正文分片而切断跨片引用，此时只拆分独占图片
        if hasReferenceLinkDefinition(markdown) {
            return segments(markdown, homeDirectory: homeDirectory)
        }
        let chunks = chunkedSegments(
            markdown,
            homeDirectory: homeDirectory,
            maxChunkUTF8Bytes: budget,
            isolatesTablesAndCodeBlocks: true
        )
        // 含图片语法但整篇在预算内且无独占图片时保持原文整段（与分片前行为一致）
        if markdown.utf8.count <= budget, chunks.count == 1, case .markdown = chunks[0] {
            return [.markdown(markdown)]
        }
        return chunks
    }

    /// 源码是否含引用式链接定义（`[label]:` 行，兼容 CRLF、空目的地与跨行标题，保守停分）
    private static func hasReferenceLinkDefinition(_ markdown: String) -> Bool {
        markdown.split(whereSeparator: \.isNewline).contains { line in
            // CommonMark 引用定义最多缩进 3 个空格；4 空格是缩进代码块，不能误判为引用定义
            let leadingSpaces = line.prefix(while: { $0 == " " }).count
            guard leadingSpaces <= 3 else { return false }
            var rest = line.dropFirst(leadingSpaces)
            guard rest.first == "[" else { return false }
            rest = rest.dropFirst()
            guard let close = rest.firstIndex(of: "]") else { return false }
            let suffix = rest[rest.index(after: close)...]
            return suffix.first == ":"
        }
    }

    /// 预览与回复共用的分片底层：按顶层块边界、超长列表的列表项边界与独占图片切分，可选将表格与围栏代码块强制独立成片
    private static func chunkedSegments(
        _ markdown: String,
        homeDirectory: String?,
        maxChunkUTF8Bytes: Int,
        isolatesTablesAndCodeBlocks: Bool
    ) -> [MarkdownSegment] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let budget = max(1, maxChunkUTF8Bytes)
        let document = Document(parsing: markdown, options: .disableSmartOpts)
        let utf8 = Array(markdown.utf8)
        var lineStarts = [0]
        for (index, byte) in utf8.enumerated() where byte == UInt8(ascii: "\n") {
            lineStarts.append(index + 1)
        }
        /// 源码位置所在行的原始行首偏移（保留首行前导缩进）
        func lineStartOffset(_ location: SourceLocation) -> Int {
            let line = min(max(location.line - 1, 0), lineStarts.count - 1)
            return lineStarts[line]
        }
        func sliceText(from start: Int, to end: Int) -> String? {
            guard start < end else { return nil }
            // 只去除开头空白行，保留首个内容行的前导空格 / 制表符（缩进代码块不能丢缩进）
            var lower = start
            while lower < end {
                var lineEnd = lower
                while lineEnd < end, utf8[lineEnd] != UInt8(ascii: "\n") { lineEnd += 1 }
                let isBlank = (lower..<lineEnd).allSatisfy { byte in
                    byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
                }
                if isBlank {
                    lower = lineEnd < end ? lineEnd + 1 : end
                    continue
                }
                break
            }
            guard lower < end else { return nil }
            // 去除尾部换行与纯空白行，保留最后一个内容行的原样内容
            var upper = end
            while upper > lower {
                var lineEnd = upper
                while lineEnd > lower, utf8[lineEnd - 1] == UInt8(ascii: "\n") || utf8[lineEnd - 1] == UInt8(ascii: "\r") {
                    lineEnd -= 1
                }
                var lineStart = lineEnd
                while lineStart > lower, utf8[lineStart - 1] != UInt8(ascii: "\n") { lineStart -= 1 }
                let isBlank = (lineStart..<lineEnd).allSatisfy { byte in
                    byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") || byte == UInt8(ascii: "\r")
                }
                if isBlank {
                    upper = lineStart
                } else {
                    upper = lineEnd
                    break
                }
            }
            guard lower < upper else { return nil }
            return String(decoding: utf8[lower..<upper], as: UTF8.self)
        }

        enum Unit {
            /// `orderedNumber` 非 nil 表示展开后的有序列表项真实序号（分片以该项开头时需重编首行前缀）
            case text(start: Int, end: Int, orderedNumber: Int?)
            /// 表格 / 围栏代码块：整篇超预算时独立成片，不腰斩也不与相邻段落混在同一大块
            case isolated(start: Int, end: Int)
            case image(alt: String, url: URL)
        }

        let topBlocks = Array(document.blockChildren)
        let blockStarts: [Int?] = topBlocks.map { $0.range.map { lineStartOffset($0.lowerBound) } }
        let isolateBlocks = isolatesTablesAndCodeBlocks && utf8.count > budget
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

            if isolateBlocks, child is Table || child is CodeBlock {
                units.append(.isolated(start: blockStart, end: blockEnd))
                continue
            }

            // 超长连续列表按顶层 ListItem 边界展开，保留原始前缀（- / 1. / 2.），防止单块几十上百 KB 拖慢 CoreText
            if (blockEnd - blockStart) > budget {
                let listItems: [ListItem]?
                let orderedStart: Int?
                if let unordered = child as? UnorderedList {
                    listItems = Array(unordered.listItems)
                    orderedStart = nil
                } else if let ordered = child as? OrderedList {
                    listItems = Array(ordered.listItems)
                    orderedStart = Int(ordered.startIndex)
                } else {
                    listItems = nil
                    orderedStart = nil
                }
                if let listItems, listItems.count > 1 {
                    let itemStarts = listItems.enumerated().map { idx, item -> Int in
                        if idx == 0 { return blockStart }
                        return item.range.map { max(blockStart, min(lineStartOffset($0.lowerBound), blockEnd)) } ?? blockStart
                    }
                    for itemIdx in 0..<itemStarts.count {
                        let s = itemStarts[itemIdx]
                        let e = itemIdx + 1 < itemStarts.count ? itemStarts[itemIdx + 1] : blockEnd
                        if s < e {
                            let orderedNumber = orderedStart.map { $0 + itemIdx }
                            units.append(.text(start: s, end: e, orderedNumber: orderedNumber))
                        }
                    }
                    continue
                }
            }

            units.append(.text(start: blockStart, end: blockEnd, orderedNumber: nil))
        }

        var result: [MarkdownSegment] = []
        var chunkStart: Int?
        var chunkEnd = 0
        var chunkOrderNumber: Int?
        /// 分片首个单元为有序列表项时的项末字节偏移（用于仅调整该项续行缩进）
        var chunkOrderItemEnd = 0

        func flushChunk() {
            guard let start = chunkStart else { return }
            if var text = sliceText(from: start, to: chunkEnd) {
                if let chunkOrderNumber {
                    let firstItemLines: Int? = if chunkOrderItemEnd < chunkEnd {
                        (start..<chunkOrderItemEnd).reduce(0) { $0 + (utf8[$1] == UInt8(ascii: "\n") ? 1 : 0) }
                    } else {
                        nil
                    }
                    text = renumberOrderedChunk(text, number: chunkOrderNumber, firstItemLineCount: firstItemLines)
                }
                result.append(.markdown(text))
            }
            chunkStart = nil
            chunkEnd = 0
            chunkOrderNumber = nil
            chunkOrderItemEnd = 0
        }

        for unit in units {
            switch unit {
            case .image(let alt, let url):
                flushChunk()
                result.append(.image(alt: alt, url: url))
            case .isolated(let start, let end):
                flushChunk()
                if let text = sliceText(from: start, to: end) {
                    result.append(.markdown(text))
                }
            case .text(let start, let end, let orderedNumber):
                if let currentStart = chunkStart {
                    // 若前后文本不连续（中间有跳过块）或合并后超过预算，先落盘当前分片
                    if start != chunkEnd || (end - currentStart) > budget {
                        flushChunk()
                        chunkStart = start
                        chunkEnd = end
                        chunkOrderNumber = orderedNumber
                        chunkOrderItemEnd = end
                    } else {
                        chunkEnd = end
                    }
                } else {
                    chunkStart = start
                    chunkEnd = end
                    chunkOrderNumber = orderedNumber
                    chunkOrderItemEnd = end
                }
            }
        }
        flushChunk()
        return result
    }

    /// 将分片首行的有序列表数字前缀替换为真实序号；标记变宽时同步为首项非空续行补等量空格，保留缩进与 `.` / `)` 分隔符
    private static func renumberOrderedChunk(_ text: String, number: Int, firstItemLineCount: Int?) -> String {
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        guard !lines.isEmpty else { return text }
        let firstLine = lines[0]
        var index = firstLine.startIndex
        while index < firstLine.endIndex, firstLine[index] == " " || firstLine[index] == "\t" {
            index = firstLine.index(after: index)
        }
        let numberStart = index
        while index < firstLine.endIndex, firstLine[index].isNumber {
            index = firstLine.index(after: index)
        }
        guard index > numberStart, index < firstLine.endIndex, firstLine[index] == "." || firstLine[index] == ")" else {
            return text
        }
        let originalWidth = firstLine.distance(from: numberStart, to: index)
        let replacementNumber = String(number)
        lines[0] = Substring(String(firstLine[..<numberStart]) + replacementNumber + String(firstLine[index...]))
        let delta = replacementNumber.count - originalWidth
        if delta > 0 {
            let limit = min(firstItemLineCount ?? lines.count, lines.count)
            if limit > 1 {
                for lineIndex in 1..<limit where !lines[lineIndex].allSatisfy(\.isWhitespace) {
                    lines[lineIndex] = Substring(String(repeating: " ", count: delta) + String(lines[lineIndex]))
                }
            }
        }
        return lines.joined(separator: "\n")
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
