import AppKit
import LuluBotCore
import SwiftUI

/// Markdown 富文本渲染：块级结构来自 MarkdownDocument，行内样式交给 SwiftUI Text
struct MarkdownView: View {
    let blocks: [MarkdownBlock]

    /// 块与块之间的垂直间距
    static let blockSpacing: CGFloat = 10

    init(_ markdown: String) {
        blocks = MarkdownCache.blocks(for: markdown)
    }

    init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

/// 解析结果缓存（同时预渲染行内代码样式，避免每次滚动/悬停重复遍历 AttributedString runs）
@MainActor
enum MarkdownCache {
    /// 最多缓存的文档数
    private static let capacity = 96
    private static var storage: [String: [MarkdownBlock]] = [:]

    static func blocks(for markdown: String) -> [MarkdownBlock] {
        if let cached = storage[markdown] { return cached }
        if storage.count >= capacity { storage.removeAll(keepingCapacity: true) }
        let parsed = MarkdownDocument.parse(markdown).map(prestyle)
        storage[markdown] = parsed
        return parsed
    }

    private static func prestyle(_ block: MarkdownBlock) -> MarkdownBlock {
        switch block {
        case .paragraph(let text):
            return .paragraph(styledInline(text))
        case .heading(let level, let text):
            return .heading(level: level, styledInline(text))
        case .blockQuote(let children):
            return .blockQuote(children.map(prestyle))
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map { item in
                MarkdownListItem(checkbox: item.checkbox, blocks: item.blocks.map(prestyle))
            })
        case .table(let alignments, let header, let rows):
            return .table(
                alignments: alignments,
                header: header.map(styledInline),
                rows: rows.map { $0.map(styledInline) }
            )
        case .codeBlock, .thematicBreak, .image:
            return block
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    /// 正文行距
    private static let lineSpacing: CGFloat = 3

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .lineSpacing(Self.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            Text(text)
                .font(Self.headingFont(level))
                .padding(.top, level <= 2 ? 6 : 2)
                .fixedSize(horizontal: false, vertical: true)
        case .image(let alt, let url):
            InlineMarkdownImageView(alt: alt, url: url)
        case .codeBlock(let language, let code):
            CodeBlockView(language: language, code: code)
        case .blockQuote(let children):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(.tertiary)
                    .frame(width: 3)
                MarkdownView(blocks: children)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            ListBlockView(ordered: ordered, start: start, items: items)
        case .table(let alignments, let header, let rows):
            TableBlockView(alignments: alignments, header: header, rows: rows)
        case .thematicBreak:
            Divider()
                .padding(.vertical, 4)
        }
    }

    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.weight(.semibold)
        case 2: return .title3.weight(.semibold)
        case 3: return .headline
        default: return .body.weight(.semibold)
        }
    }
}

/// 行内代码：等宽字体 + 浅色底，其余样式由 SwiftUI 按 inlinePresentationIntent 渲染
func styledInline(_ text: AttributedString) -> AttributedString {
    var result = text
    for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
        result[run.range].font = .system(.callout, design: .monospaced)
        result[run.range].backgroundColor = Color(nsColor: .quaternaryLabelColor).opacity(0.5)
    }
    return result
}

// MARK: - 列表

private struct ListBlockView: View {
    let ordered: Bool
    let start: Int
    let items: [MarkdownListItem]

    /// 有序列表序号列宽（容纳两位数序号与句点）
    private static let orderedMarkerWidth: CGFloat = 22
    /// 无序列表与任务列表标记列宽
    private static let bulletMarkerWidth: CGFloat = 14
    /// 列表项之间的间距
    private static let itemSpacing: CGFloat = 5

    var body: some View {
        VStack(alignment: .leading, spacing: Self.itemSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(index: index, item: item)
                    VStack(alignment: .leading, spacing: Self.itemSpacing) {
                        ForEach(Array(item.blocks.enumerated()), id: \.offset) { _, block in
                            MarkdownBlockView(block: block)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func marker(index: Int, item: MarkdownListItem) -> some View {
        if let checked = item.checkbox {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary))
                .frame(width: Self.bulletMarkerWidth + 4, alignment: .leading)
        } else if ordered {
            Text("\(start + index).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: Self.orderedMarkerWidth, alignment: .trailing)
        } else {
            Text("•")
                .foregroundStyle(.secondary)
                .frame(width: Self.bulletMarkerWidth, alignment: .center)
        }
    }
}

// MARK: - 代码块

private struct CodeBlockView: View {
    let language: String?
    let code: String

    @State private var copied = false
    @State private var isHovering = false

    /// 代码块圆角
    private static let cornerRadius: CGFloat = DS.Radius.sm
    /// 「已复制」提示持续时间
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? L("代码", "Code"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyToPasteboard(code)
                    copied = true
                    Task {
                        try? await Task.sleep(for: Self.copiedFeedbackDuration)
                        copied = false
                    }
                } label: {
                    Label(copied ? L("已复制", "Copied") : L("复制", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .opacity(isHovering || copied ? 1 : 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 26)

            Divider()

            ScrollView(.horizontal) {
                Text(code)
                    .font(.system(.callout, design: .monospaced))
                    .lineSpacing(2)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .scrollIndicators(.automatic)
        }
        .background(.quinary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.separator)
        }
        .onHover { isHovering = $0 }
    }
}

// MARK: - 表格

private struct TableBlockView: View {
    let alignments: [MarkdownColumnAlignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]

    /// 表格圆角
    private static let cornerRadius: CGFloat = DS.Radius.sm
    /// 单元格最大宽度，超出换行
    private static let maxCellWidth: CGFloat = 320

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column)
                            .font(.body.weight(.semibold))
                    }
                }
                .background(.quinary)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Divider()
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { column, text in
                            cell(text, column: column)
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .strokeBorder(.separator)
            }
            .padding(1)
        }
        .scrollIndicators(.automatic)
    }

    private func cell(_ text: AttributedString, column: Int) -> some View {
        let alignment = alignments.indices.contains(column) ? alignments[column] : .leading
        return CappedWidth(maxWidth: Self.maxCellWidth) {
            Text(text).multilineTextAlignment(alignment.textAlignment)
        }
            .frame(minWidth: 60, maxWidth: Self.maxCellWidth, alignment: alignment.frameAlignment)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .gridColumnAlignment(alignment.horizontalAlignment)
    }
}

/// 把宽度提议钳到 maxWidth 再交给子视图：横向 ScrollView 给的宽度提议是无限宽，
/// Text 会按单行测高，随后被 frame 限宽换行，多出的行溢出盖住下一行
private struct CappedWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

private extension MarkdownColumnAlignment {
    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}
