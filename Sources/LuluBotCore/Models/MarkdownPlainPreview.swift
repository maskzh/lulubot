// 仅 App 使用，Linux 不可用
#if canImport(Darwin)
import Foundation
import Markdown

extension MarkdownDocument {
    /// 纯文本预览默认字符上限（列表副标题、通知摘要等单行预览）
    public static let defaultPlainPreviewLimit = 200
    /// 单遍遍历最多扫描的源字符数，防止超长输入拖慢主线程
    public static let maxPlainPreviewScanCharacters = 4096
    /// 冷缓存超长回复单行占位文本的字符上限（仅作 `-b0` 极轻占位，避免主线程整篇排版）
    public static let defaultReplyPlaceholderCharacters = 200
    /// 冷缓存超长回复占位提取时最多扫描的源字符数（零 AST 零正则的极轻前缀提取）
    private static let replyPlaceholderScanCharacters = 400

    /// 冷缓存超长回复的极轻单行占位文本：只扫描前 400 字符并折叠连续空白，达到上限即停，不解析 Markdown
    public static func replyPlaceholder(_ markdown: String, limit: Int = defaultReplyPlaceholderCharacters) -> String {
        guard limit > 0, !markdown.isEmpty else { return "" }
        var result = ""
        var count = 0
        var pendingSpace = false
        var scanned = 0
        for char in markdown {
            guard scanned < Self.replyPlaceholderScanCharacters, count < limit else { break }
            scanned += 1
            if char.isWhitespace {
                if count > 0 { pendingSpace = true }
                continue
            }
            if pendingSpace {
                pendingSpace = false
                guard count + 2 <= limit else { break }
                result.append(" ")
                count += 1
            }
            result.append(char)
            count += 1
        }
        return result
    }

    /// 纯文本预览：用 cmark-gfm 轻量遍历提取文本，折叠连续空白为单空格，达到 `limit` 字符即早停
    public static func plainPreview(_ markdown: String, limit: Int = defaultPlainPreviewLimit) -> String {
        guard limit > 0, !markdown.isEmpty else { return "" }
        let document = Document(parsing: previewWindow(markdown), options: [.disableSmartOpts, .disableSourcePosOpts])
        var builder = PlainPreviewBuilder(limit: limit)
        walk(document, into: &builder)
        return builder.text
    }

    /// 超长输入截断到扫描预算，并保守裁掉被腰斩的最后一行与未闭合链接目标
    private static func previewWindow(_ markdown: String) -> String {
        guard let cutoff = markdown.index(markdown.startIndex, offsetBy: maxPlainPreviewScanCharacters, limitedBy: markdown.endIndex),
              cutoff < markdown.endIndex else { return markdown }
        var window = String(markdown[..<cutoff])
        if let newline = window.lastIndex(where: \.isNewline) {
            if window[..<newline].contains(where: { !$0.isWhitespace }) { window = String(window[..<newline]) }
            else if isTruncatedReference(window[window.index(after: newline)...]) { return "" }
        } else if isTruncatedReference(window[...]) { return "" }
        guard let open = window.range(of: "](", options: .backwards) else { return window }
        let target = window[open.upperBound...].drop(while: \.isWhitespace)
        var depth = 1, escaped = false, sawAngleEnd = false, closed = false
        if target.first == "<" {
            for char in target.dropFirst() {
                if escaped { escaped = false; continue }
                if char == "\\" { escaped = true; continue }
                if char == ">" { sawAngleEnd = true; continue }
                if sawAngleEnd, char == ")" { closed = true; break }
            }
        } else {
            for char in target {
                if escaped { escaped = false; continue }
                if char == "\\" { escaped = true; continue }
                if char == "(" { depth += 1 }
                if char == ")" { depth -= 1; if depth == 0 { closed = true; break } }
            }
        }
        return closed ? window : String(window[..<open.lowerBound])
    }
    /// 判断被截断的末行是否像引用定义残片（`[label]: ...`）
    private static func isTruncatedReference(_ line: Substring) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("[") && trimmed.contains("]:")
    }
    /// 遍历 cmark-gfm AST 收集纯文本：Link / Image 只取子节点文本，不输出目标地址
    private static func walk(_ markup: any Markup, into builder: inout PlainPreviewBuilder) {
        guard !builder.isFull else { return }
        switch markup {
        case let text as Text: builder.append(text.string)
        case let code as InlineCode: builder.append(code.code)
        case let code as CodeBlock: builder.append(code.code)
        case let html as HTMLBlock: builder.append(stripHTML(html.rawHTML))
        case let html as InlineHTML: builder.append(stripHTML(html.rawHTML))
        case is SoftBreak, is LineBreak: builder.append(" ")
        case is ThematicBreak: return
        default:
            // 块边界与表格单元格之间自动按空格分隔
            let separated = markup is BlockMarkup || markup is Table.Cell
            if separated { builder.append(" ") }
            for child in markup.children {
                if builder.isFull { break }
                walk(child, into: &builder)
            }
            if separated { builder.append(" ") }
        }
    }
    /// 剥掉 HTML 标签保留标签内文字，标签位置替换为空格避免文字粘连
    private static func stripHTML(_ raw: String) -> String {
        var result = "", inTag = false
        for char in raw {
            if char == "<" { inTag = true; result.append(" ") }
            else if char == ">" { inTag = false }
            else if !inTag { result.append(char) }
        }
        return result
    }
}
/// 纯文本预览输出缓冲：折叠连续空白为单空格，达到上限即停止
private struct PlainPreviewBuilder {
    let limit: Int
    private(set) var text = ""
    private(set) var count = 0
    private var pendingSpace = false
    private var isStopped = false
    var isFull: Bool { count >= limit || isStopped }

    init(limit: Int) {
        self.limit = limit
    }

    mutating func append(_ string: String) {
        for char in string {
            if isFull { break }
            append(char)
        }
    }

    mutating func append(_ char: Character) {
        guard !isFull else { return }
        if char.isWhitespace {
            if count > 0 { pendingSpace = true }
            return
        }
        if pendingSpace {
            pendingSpace = false
            // 放不下「空格 + 下一字符」时直接停写，避免粘连
            if count + 2 > limit { isStopped = true; return }
            text.append(" "); count += 1
        }
        text.append(char); count += 1
    }
}
#endif
