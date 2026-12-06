import A2UICore
import A2UISwiftUI
import Charts
import LuluBotCore
import SwiftUI

// MARK: - Lulu Bot 扩展组件库：表格与图表的视图实现（Mac 与 iOS 共用）

@MainActor
enum LuluA2UIExtensionCatalog {
    /// 与 server 校验用的 schema 同一 catalogId，渲染时与基础组件库一起注册
    static let catalog = Catalog(
        id: LuluA2UIExtensions.catalogId,
        protocolVersion: .v10,
        components: [
            ComponentImplementation(api: LuluA2UIExtensions.tableAPI) { node in LuluA2UITable(node: node) },
            ComponentImplementation(api: LuluA2UIExtensions.chartAPI) { node in LuluA2UIChart(node: node) }
        ]
    )
}

/// 表格：沿用消息里 Markdown 表格的外观
private struct LuluA2UITable: View {
    let node: Node
    @Environment(\.chatFontSize) private var chatFontSize

    var body: some View {
        if let table = A2UITable(node: node) {
            TableBlockView(
                alignments: table.columns.map(\.alignment.markdownAlignment),
                header: table.columns.map { AttributedString($0.label) },
                rows: table.rows.map { $0.map { AttributedString($0) } },
                chatFontSize: chatFontSize
            )
            .accessibilityIdentifier("a2ui-\(node.id)")
        }
    }
}

/// 图表：柱状 / 折线 / 饼图；多系列时按系列着色并显示图例，单系列用品牌色
private struct LuluA2UIChart: View {
    let node: Node

    var body: some View {
        if let chart = A2UIChart(node: node) {
            VStack(alignment: .leading, spacing: DS.Spacing.sm) {
                if let title = chart.title {
                    Text(title)
                        .font(.system(size: A2UIMetrics.fieldLabelFontSize, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                plot(chart)
                    .frame(height: DS.Layout.chartHeight)
            }
            .accessibilityIdentifier("a2ui-\(node.id)")
        }
    }

    private func plot(_ chart: A2UIChart) -> some View {
        let hasSeries = chart.points.contains { $0.series != nil }
        return Chart(Array(chart.points.enumerated()), id: \.offset) { _, point in
            switch chart.kind {
            case .bar:
                if hasSeries {
                    BarMark(x: .value("label", point.label), y: .value("value", point.value))
                        .foregroundStyle(by: .value("series", point.series ?? ""))
                        .position(by: .value("series", point.series ?? ""))
                } else {
                    BarMark(x: .value("label", point.label), y: .value("value", point.value))
                        .foregroundStyle(BrandTheme.accent)
                }
            case .line:
                if hasSeries {
                    LineMark(x: .value("label", point.label), y: .value("value", point.value))
                        .foregroundStyle(by: .value("series", point.series ?? ""))
                        .symbol(by: .value("series", point.series ?? ""))
                } else {
                    LineMark(x: .value("label", point.label), y: .value("value", point.value))
                        .foregroundStyle(BrandTheme.accent)
                        .symbol(.circle)
                }
            case .pie:
                SectorMark(angle: .value("value", point.value))
                    .foregroundStyle(by: .value("label", point.label))
            }
        }
        .chartForegroundStyleScale(range: BrandTheme.chartPalette)
    }
}

private extension A2UITable.Alignment {
    var markdownAlignment: MarkdownColumnAlignment {
        switch self {
        case .start: return .leading
        case .center: return .center
        case .end: return .trailing
        }
    }
}
