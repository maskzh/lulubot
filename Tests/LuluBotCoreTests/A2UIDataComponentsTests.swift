import A2UICore
import BasicCatalog
import Foundation
import Testing
@testable import LuluBotCore

@Suite("A2UI 扩展组件：表格与图表")
struct A2UIDataComponentsTests {
    private let tag: A2UIValue = .string(LuluA2UIExtensions.catalogId)

    private func card(_ extra: [[String: A2UIValue]]) -> [[String: A2UIValue]] {
        [["id": .string("root"), "component": .string("Column"), "children": .array(extra.compactMap { $0["id"] })]] + extra
    }

    private var table: [String: A2UIValue] {
        [
            "id": .string("t"), "@catalogId": tag, "component": .string("Table"),
            "columns": .array([
                .object(["key": .string("name"), "label": .string("服务")]),
                .object(["key": .string("p99"), "label": .string("P99 (ms)"), "align": .string("end")])
            ]),
            "rows": .object(["@path": .string("/rows")])
        ]
    }

    private var chart: [String: A2UIValue] {
        [
            "id": .string("c"), "@catalogId": tag, "component": .string("Chart"), "type": .string("bar"),
            "title": .string("每日发布"),
            "chartData": .array([
                .object(["label": .string("周一"), "value": .int(3)]),
                .object(["label": .string("周二"), "value": .double(4.5), "series": .string("失败")])
            ])
        ]
    }

    @Test("校验器接受用 @catalogId 标注的表格与图表")
    func validatorAcceptsTableAndChart() async throws {
        try await A2UISurfaceValidator.validate(
            surfaceId: "data",
            components: card([table, chart]),
            data: ["rows": .array([.object(["name": .string("api"), "p99": .int(120)])])]
        )
    }

    @Test("校验器按扩展组件的 schema 拒绝不支持的图表类型与缺列的表格")
    func validatorRejectsInvalidData() async throws {
        var badChart = chart
        badChart["type"] = .string("radar")
        var badTable = table
        badTable["columns"] = nil
        for (id, component) in [("bad-chart", badChart), ("bad-table", badTable)] {
            let error = await #expect(throws: A2UISurfaceValidator.ValidationFailure.self) {
                try await A2UISurfaceValidator.validate(surfaceId: id, components: card([component]), data: nil)
            }
            #expect(error?.message.contains("CATALOG_NOT_FOUND") == false)
        }
    }

    @Test("扩展组件漏标 @catalogId 时自动补上，已标注的与基础组件不动")
    func tagsExtensionComponents() async throws {
        var untagged = chart
        untagged["@catalogId"] = nil
        let components = card([untagged, table])
        let tagged = BotSurface.taggingExtensionComponents(components)
        #expect(tagged[1]["@catalogId"] == tag)
        #expect(tagged[2] == table)
        #expect(tagged[0]["@catalogId"] == nil)
        try await A2UISurfaceValidator.validate(surfaceId: "untagged", components: tagged, data: nil)
    }

    @Test("表格按列顺序取单元格文本，整数值的小数不带 .0，缺的单元格为空")
    func parsesTable() throws {
        let rows: A2UIValue = .array([
            .object(["name": .string("api"), "p99": .double(120)]),
            .object(["name": .string("web")])
        ])
        let parsed = try #require(A2UITable(columns: table["columns"], rows: rows))
        #expect(parsed.columns.map(\.label) == ["服务", "P99 (ms)"])
        #expect(parsed.columns.map(\.alignment) == [.start, .end])
        #expect(parsed.rows == [["api", "120"], ["web", ""]])
    }

    @Test("图表解析类型、标题与数据点，缺 label 或 value 的点跳过")
    func parsesChart() throws {
        var data = chart["chartData"]!
        if case .array(var items) = data {
            items.append(.object(["label": .string("坏点")]))
            data = .array(items)
        }
        let parsed = try #require(A2UIChart(type: chart["type"], title: chart["title"], data: data))
        #expect(parsed.kind == .bar)
        #expect(parsed.title == "每日发布")
        #expect(parsed.points == [
            A2UIChart.Point(label: "周一", value: 3, series: nil),
            A2UIChart.Point(label: "周二", value: 4.5, series: "失败")
        ])
        #expect(A2UIChart(type: .string("radar"), title: nil, data: data) == nil)
    }

    @Test("从官方渲染器解析出的节点取表格与图表：rows 走数据绑定，chartData 用字面量")
    @MainActor
    func readsResolvedNodes() throws {
        let processor = MessageProcessor(
            catalogs: [BasicCatalog.makeCatalog(version: .v10), LuluA2UIExtensions.schemaCatalog],
            validationConfig: ValidationConfig(protocolVersion: .v10)
        )
        defer { processor.dispose() }
        let envelope = try BotSurface.makeCreateSurfaceEnvelopeData(
            surfaceId: "nodes",
            components: card([table, chart]),
            data: ["rows": .array([.object(["name": .string("api"), "p99": .int(120)])])]
        )
        processor.process(messages: try AgentToRendererMessage.parseAll(from: envelope, protocolVersion: .v10))
        let children = try #require(processor.surfaceGroupModel["nodes"]?.rootNode).children(for: "children")
        let tableNode = try #require(children.first { $0.id == "t" })
        let chartNode = try #require(children.first { $0.id == "c" })
        #expect(A2UITable(node: tableNode)?.rows == [["api", "120"]])
        #expect(A2UIChart(node: chartNode)?.points.count == 2)
        #expect(A2UIChart(node: chartNode)?.title == "每日发布")
    }

    @Test("提示词里的表格 / 图表示例能通过 render_card 的补标注与校验")
    func instructionExampleIsValid() async throws {
        let template = BotInstructions.defaultTemplate
        let section = try #require(template.range(of: "表格与图表（Lulu Bot 扩展组件"))
        let start = try #require(template.range(of: "示例：`", range: section.upperBound..<template.endIndex))
        let end = try #require(template.range(of: "`。", range: start.upperBound..<template.endIndex))
        let example = try #require(
            try JSONSerialization.jsonObject(with: Data(template[start.upperBound..<end.lowerBound].utf8)) as? [String: Any]
        )
        let rawComponents = try #require(example["components"] as? [[String: Any]])
        let components: [[String: A2UIValue]] = rawComponents.compactMap {
            guard case .object(let object)? = A2UIValue(foundationObject: $0) else { return nil }
            return object
        }
        try await A2UISurfaceValidator.validate(
            surfaceId: "example",
            components: BotSurface.taggingExtensionComponents(BotSurface.normalizingBindings(components)),
            data: nil
        )
    }
}
