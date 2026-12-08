import LuluBotCore
import SwiftUI

// MARK: - 表格

/// Markdown 与 A2UI 共用的表格视图：
/// - 表头底色以单块整宽整高矩形绘制，避免 SwiftUI GridRow 背景按单元格分裂及跨视口列圆角畸变
/// - 圆角裁切与外框描边包在横向滚动容器外层，确保宽表滚动时四角外框完整闭合，窄表紧贴内容宽度
struct TableBlockView: View {
    let alignments: [MarkdownColumnAlignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]
    let chatFontSize: ChatFontSize

    /// 表格外框连续圆角
    private static let cornerRadius: CGFloat = DS.Radius.sm
    /// 表格单元格最小宽度
    private static let minCellWidth: CGFloat = DS.Layout.tableCellMinWidth
    /// 表格单元格最大宽度，超出自动换行
    private static let maxCellWidth: CGFloat = DS.Layout.tableCellMaxWidth

    private var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    /// 表格横向滚动容器的内容缓存键
    private struct CacheKey: Equatable {
        let alignments: [MarkdownColumnAlignment]
        let header: [AttributedString]
        let rows: [[AttributedString]]
        let chatFontSize: ChatFontSize
    }

    var body: some View {
        let columns = columnCount
        if columns > 0 {
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            let cacheKey = CacheKey(alignments: alignments, header: header, rows: rows, chatFontSize: chatFontSize)
            #if os(macOS)
            // macOS 使用单棵表格树：窄表紧贴内容宽度不横滚，宽表自动启用横向滚动且外边框完整闭合，彻底消除 ViewThatFits 双树构造与双倍测量
            HorizontalPassthroughScrollView(cacheKey: cacheKey, hugsContentWidth: true) {
                tableContent(columnCount: columns)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.separator)
            }
            #else
            ViewThatFits(in: .horizontal) {
                tableContent(columnCount: columns)
                HorizontalPassthroughScrollView(cacheKey: cacheKey) {
                    tableContent(columnCount: columns)
                }
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.separator)
            }
            #endif
        }
    }

    private func tableContent(columnCount: Int) -> some View {
        TableLayout(
            columnCount: columnCount,
            rowCount: 1 + rows.count,
            alignments: alignments,
            minCellWidth: Self.minCellWidth,
            maxCellWidth: Self.maxCellWidth
        ) {
            Rectangle()
                .fill(DS.Surface.blockFill)
            ForEach(0..<rows.count, id: \.self) { _ in
                Divider()
            }
            ForEach(0..<columnCount, id: \.self) { column in
                let text = header.indices.contains(column) ? header[column] : AttributedString()
                cell(text, column: column)
                    .font(.system(size: chatFontSize.bodyPointSize, weight: .semibold))
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                ForEach(0..<columnCount, id: \.self) { column in
                    let text = row.indices.contains(column) ? row[column] : AttributedString()
                    cell(text, column: column)
                        .font(.system(size: chatFontSize.bodyPointSize))
                }
            }
        }
    }

    private func cell(_ text: AttributedString, column: Int) -> some View {
        let alignment = alignments.indices.contains(column) ? alignments[column] : .leading
        return Text(text)
            .multilineTextAlignment(alignment.textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DS.Spacing.lg)
            .padding(.vertical, DS.Spacing.sm)
    }
}

/// 单遍同步表格布局：子视图顺序依次为 [表头底色矩形, 行分割线..., 表头与正文单元格...]
private struct TableLayout: Layout {
    let columnCount: Int
    let rowCount: Int
    let alignments: [MarkdownColumnAlignment]
    let minCellWidth: CGFloat
    let maxCellWidth: CGFloat

    struct Cache {
        var isValid = false
        var columnWidths: [CGFloat] = []
        var rowHeights: [CGFloat] = []
        var cellSizes: [CGSize] = []
        var dividerHeight: CGFloat = 0
        var totalSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.isValid = false
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        if !cache.isValid
            || cache.columnWidths.count != columnCount
            || cache.rowHeights.count != rowCount
            || cache.cellSizes.count != rowCount * columnCount {
            compute(subviews: subviews, cache: &cache)
        }
        return cache.totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        if !cache.isValid
            || cache.columnWidths.count != columnCount
            || cache.rowHeights.count != rowCount
            || cache.cellSizes.count != rowCount * columnCount {
            compute(subviews: subviews, cache: &cache)
        }
        guard columnCount > 0, rowCount > 0, !subviews.isEmpty else { return }

        let dividerCount = max(0, rowCount - 1)
        let cellStart = 1 + dividerCount

        subviews[0].place(
            at: bounds.origin,
            proposal: ProposedViewSize(width: bounds.width, height: cache.rowHeights[0])
        )

        var y = bounds.minY
        for row in 0..<rowCount {
            if row > 0 {
                if row < subviews.count {
                    subviews[row].place(
                        at: CGPoint(x: bounds.minX, y: y),
                        proposal: ProposedViewSize(width: bounds.width, height: cache.dividerHeight)
                    )
                }
                y += cache.dividerHeight
            }
            let rowHeight = cache.rowHeights[row]
            var x = bounds.minX
            for column in 0..<columnCount {
                let flatIndex = row * columnCount + column
                let subviewIndex = cellStart + flatIndex
                let columnWidth = cache.columnWidths[column]
                if subviewIndex < subviews.count, flatIndex < cache.cellSizes.count {
                    let size = cache.cellSizes[flatIndex]
                    let alignment = alignments.indices.contains(column) ? alignments[column] : .leading
                    let cellX: CGFloat
                    switch alignment {
                    case .leading: cellX = x
                    case .center: cellX = x + (columnWidth - size.width) / 2
                    case .trailing: cellX = x + columnWidth - size.width
                    }
                    let cellY = y + (rowHeight - size.height) / 2
                    subviews[subviewIndex].place(
                        at: CGPoint(x: cellX, y: cellY),
                        proposal: ProposedViewSize(width: size.width, height: size.height)
                    )
                }
                x += columnWidth
            }
            y += rowHeight
        }
    }

    private func compute(subviews: Subviews, cache: inout Cache) {
        guard columnCount > 0, rowCount > 0 else {
            cache = Cache()
            return
        }
        let dividerCount = max(0, rowCount - 1)
        let cellStart = 1 + dividerCount
        let dividerHeight = dividerCount > 0 && subviews.count > 1
            ? subviews[1].sizeThatFits(.unspecified).height
            : 0
        var columnWidths = Array(repeating: minCellWidth, count: columnCount)
        var rowHeights = Array(repeating: CGFloat(0), count: rowCount)
        let cellProposal = ProposedViewSize(width: maxCellWidth, height: nil)
        var cellSizes: [CGSize] = []
        cellSizes.reserveCapacity(rowCount * columnCount)

        for row in 0..<rowCount {
            for column in 0..<columnCount {
                let index = cellStart + row * columnCount + column
                let size = index < subviews.count ? subviews[index].sizeThatFits(cellProposal) : .zero
                cellSizes.append(size)
                columnWidths[column] = max(columnWidths[column], size.width)
                rowHeights[row] = max(rowHeights[row], size.height)
            }
        }
        let totalWidth = columnWidths.reduce(0, +)
        let totalHeight = rowHeights.reduce(0, +) + dividerHeight * CGFloat(max(0, rowCount - 1))
        cache = Cache(
            isValid: true,
            columnWidths: columnWidths,
            rowHeights: rowHeights,
            cellSizes: cellSizes,
            dividerHeight: dividerHeight,
            totalSize: CGSize(width: totalWidth, height: totalHeight)
        )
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
}
