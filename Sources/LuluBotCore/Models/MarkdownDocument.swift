import Foundation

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

/// 基于 Foundation 的 Markdown 解析（GFM：表格、删除线、任务列表），把 PresentationIntent 还原为块级树
public enum MarkdownDocument {
    public static func parse(_ markdown: String) -> [MarkdownBlock] {
        guard !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else {
            return [.paragraph(AttributedString(markdown))]
        }
        let root = Node(kind: nil)
        for run in parsed.runs {
            var text = AttributedString(parsed[run.range])
            // 软换行按换行展示：agent 习惯逐行输出，合并成一行会丢失排版
            if run.inlinePresentationIntent?.contains(.softBreak) == true {
                text = AttributedString("\n")
            }
            text.presentationIntent = nil
            let path = run.presentationIntent?.components.reversed() ?? []
            root.insert(text, along: Array(path))
        }
        return root.children.compactMap(\.block)
    }
}

/// 解析中间树：按 PresentationIntent 的 identity 归并相邻文本段
private final class Node {
    let kind: PresentationIntent.Kind?
    let identity: Int
    var children: [Node] = []
    var text = AttributedString()

    init(kind: PresentationIntent.Kind?, identity: Int = -1) {
        self.kind = kind
        self.identity = identity
    }

    func insert(_ fragment: AttributedString, along path: [PresentationIntent.IntentType]) {
        guard let head = path.first else {
            if kind == nil {
                // 无块级意图的游离文本作为段落
                let node = Node(kind: .paragraph)
                node.text = fragment
                children.append(node)
            } else {
                text += fragment
            }
            return
        }
        let child: Node
        if let last = children.last, last.identity == head.identity {
            child = last
        } else {
            child = Node(kind: head.kind, identity: head.identity)
            children.append(child)
        }
        child.insert(fragment, along: Array(path.dropFirst()))
    }

    var block: MarkdownBlock? {
        switch kind {
        case .paragraph, nil:
            if let img = Self.extractStandaloneImage(from: text) {
                return .image(alt: img.alt, url: img.url)
            }
            return .paragraph(text)
        case .header(let level):
            return .heading(level: level, text)
        case .codeBlock(let language):
            var code = String(text.characters)
            while code.hasSuffix("\n") { code.removeLast() }
            return .codeBlock(language: language.flatMap { $0.isEmpty ? nil : $0 }, code: code)
        case .thematicBreak:
            return .thematicBreak
        case .blockQuote:
            return .blockQuote(children.compactMap(\.block))
        case .orderedList, .unorderedList:
            let ordered: Bool
            if case .orderedList = kind { ordered = true } else { ordered = false }
            var start = 1
            if ordered, case .listItem(let ordinal) = children.first?.kind { start = ordinal }
            return .list(ordered: ordered, start: start, items: children.map(\.listItem))
        case .table(let columns):
            return tableBlock(columns: columns)
        default:
            // listItem / 表格行与单元格由父节点处理；其余未知意图退化为子块或段落
            let nested = children.compactMap(\.block)
            return nested.count == 1 ? nested[0] : (nested.isEmpty ? .paragraph(text) : .blockQuote(nested))
        }
    }

    private var listItem: MarkdownListItem {
        var blocks = children.compactMap(\.block)
        var checkbox: Bool?
        // Foundation 不识别任务列表语法，这里从首段前缀还原
        if case .paragraph(var first) = blocks.first {
            let raw = String(first.characters)
            for (prefix, checked) in [("[ ] ", false), ("[x] ", true), ("[X] ", true)] where raw.hasPrefix(prefix) {
                checkbox = checked
                let cut = first.index(first.startIndex, offsetByCharacters: prefix.count)
                first.removeSubrange(first.startIndex..<cut)
                blocks[0] = .paragraph(first)
                break
            }
        }
        return MarkdownListItem(checkbox: checkbox, blocks: blocks)
    }

    /// 检测仅包含单个 Markdown 图片（`![alt](urlOrPath)`）的段落并提取为独立图片块
    private static func extractStandaloneImage(from text: AttributedString) -> (alt: String, url: URL)? {
        var foundURL: URL?
        var altText = ""
        for run in text.runs {
            let slice = String(text[run.range].characters)
            if let imageURL = run.imageURL {
                if foundURL != nil && foundURL != imageURL {
                    return nil
                }
                foundURL = imageURL
                altText += slice
            } else if !slice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return nil
            }
        }
        guard let rawURL = foundURL else { return nil }
        // 本地相对/绝对路径在 Foundation Markdown 中可能不带 scheme，统一规范化为 file:// URL
        let resolved: URL
        if rawURL.scheme == nil {
            let expanded = (rawURL.path as NSString).expandingTildeInPath
            resolved = URL(fileURLWithPath: expanded)
        } else {
            resolved = rawURL
        }
        return (altText.trimmingCharacters(in: .whitespacesAndNewlines), resolved)
    }

    private func tableBlock(columns: [PresentationIntent.TableColumn]) -> MarkdownBlock {
        let alignments: [MarkdownColumnAlignment] = columns.map {
            switch $0.alignment {
            case .center: return .center
            case .right: return .trailing
            default: return .leading
            }
        }
        func cells(of row: Node) -> [AttributedString] {
            var result = Array(repeating: AttributedString(), count: alignments.count)
            for cell in row.children {
                if case .tableCell(let column) = cell.kind, result.indices.contains(column) {
                    result[column] = cell.text
                }
            }
            return result
        }
        var header: [AttributedString] = Array(repeating: AttributedString(), count: alignments.count)
        var rows: [[AttributedString]] = []
        for row in children {
            if case .tableHeaderRow = row.kind {
                header = cells(of: row)
            } else {
                rows.append(cells(of: row))
            }
        }
        return .table(alignments: alignments, header: header, rows: rows)
    }
}
