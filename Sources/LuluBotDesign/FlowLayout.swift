import SwiftUI

/// 统一自动换行的流式布局（媒体卡片组与气泡内联微胶囊混排共用；超宽子视图自动按容器宽折行不溢出）
public struct FlowLayout: Layout {
    var alignment: HorizontalAlignment = .leading
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    public init(alignment: HorizontalAlignment = .leading, spacing: CGFloat = 6) {
        self.alignment = alignment
        self.horizontalSpacing = spacing
        self.verticalSpacing = spacing
    }

    public init(alignment: HorizontalAlignment = .leading, horizontalSpacing: CGFloat, verticalSpacing: CGFloat) {
        self.alignment = alignment
        self.horizontalSpacing = horizontalSpacing
        self.verticalSpacing = verticalSpacing
    }

    public func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        let rows = arrange(maxWidth: maxWidth, subviews: subviews)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(0) { $0 + $1.height } + verticalSpacing * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: min(width, maxWidth), height: height)
    }

    public func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(maxWidth: bounds.width, subviews: subviews)
        var y = bounds.minY
        for row in rows {
            var x: CGFloat
            switch alignment {
            case .trailing: x = bounds.maxX - row.width
            case .center: x = bounds.midX - row.width / 2
            default: x = bounds.minX
            }
            for item in row.items {
                subviews[item.index].place(
                    at: CGPoint(x: x, y: y + (row.height - item.size.height) / 2),
                    proposal: ProposedViewSize(width: item.size.width, height: item.size.height)
                )
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private struct PlacedItem {
        let index: Int
        let size: CGSize
    }

    private struct Row {
        var items: [PlacedItem] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(maxWidth: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        let finiteLimit = maxWidth.isFinite && maxWidth > 0 ? maxWidth : CGFloat.infinity

        for index in subviews.indices {
            let natural = subviews[index].sizeThatFits(.unspecified)
            let itemSize = natural.width > finiteLimit
                ? subviews[index].sizeThatFits(ProposedViewSize(width: finiteLimit, height: nil))
                : natural
            let needed = current.items.isEmpty ? itemSize.width : current.width + horizontalSpacing + itemSize.width
            if needed > finiteLimit, !current.items.isEmpty {
                rows.append(current)
                current = Row()
            }
            current.width = current.items.isEmpty ? itemSize.width : current.width + horizontalSpacing + itemSize.width
            current.height = max(current.height, itemSize.height)
            current.items.append(PlacedItem(index: index, size: itemSize))
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }
}
