#if canImport(A2UICore)
import A2UICore
import JSONSchema
#endif
import Foundation

/// Lulu Bot 扩展 A2UI 组件库：在基础组件库之外补表格与图表。
/// 照 A2UI 官方「自定义组件库」做法：独立 catalogId，与基础库一起注册，卡片里的扩展组件用 `"@catalogId"` 标注来源
public enum LuluA2UIExtensions {
    /// 扩展组件库标识（Agent 在 Table / Chart 组件上用 `"@catalogId"` 标注）
    public static let catalogId = "https://lulubot.app/a2ui/catalogs/lulu/v1/catalog.json"
    /// 表格组件名
    public static let table = "Table"
    /// 图表组件名
    public static let chart = "Chart"
}

#if canImport(A2UICore)
extension LuluA2UIExtensions {
    /// 数据属性的绑定与动态字符串定义：$ref 名为 DataBinding / DynamicString 时渲染器按绑定解析 `{"@path"}`
    private static let sharedDefs = """
        "$defs": {
          "DataBinding": {"type": "object", "properties": {"@path": {"type": "string"}}, "required": ["@path"]},
          "DynamicString": {"type": ["string", "object"]}
        }
        """

    /// 表格：columns 定义列（key 对应行对象的字段），rows 为行对象数组或数据绑定
    public static let tableAPI = AnyComponentAPI(name: table, schema: try! Schema(instance: """
        {
          "type": "object",
          "description": "Data table. Each row is an object keyed by column key.",
          "properties": {
            "component": {"const": "Table"},
            "columns": {
              "type": "array", "minItems": 1,
              "items": {
                "type": "object",
                "properties": {
                  "key": {"type": "string"},
                  "label": {"type": "string"},
                  "align": {"type": "string", "enum": ["start", "center", "end"]}
                },
                "required": ["key", "label"]
              }
            },
            "rows": {"oneOf": [{"type": "array", "items": {"type": "object"}}, {"$ref": "#/$defs/DataBinding"}]}
          },
          "required": ["component", "columns", "rows"],
          \(sharedDefs)
        }
        """))

    /// 图表：type 为柱状 / 折线 / 饼图，chartData 为 {label, value, series?} 数组或数据绑定（同社区 rizzcharts 示例）
    public static let chartAPI = AnyComponentAPI(name: chart, schema: try! Schema(instance: """
        {
          "type": "object",
          "description": "Chart. Items with the same series form one line or bar group.",
          "properties": {
            "component": {"const": "Chart"},
            "type": {"type": "string", "enum": ["bar", "line", "pie"]},
            "title": {"$ref": "#/$defs/DynamicString"},
            "chartData": {
              "oneOf": [
                {
                  "type": "array",
                  "items": {
                    "type": "object",
                    "properties": {"label": {"type": "string"}, "value": {"type": "number"}, "series": {"type": "string"}},
                    "required": ["label", "value"]
                  }
                },
                {"$ref": "#/$defs/DataBinding"}
              ]
            }
          },
          "required": ["component", "type", "chartData"],
          \(sharedDefs)
        }
        """))

    /// 只含 schema 的扩展组件库（server 校验用；渲染端用同一 catalogId 注册视图实现）
    public static let schemaCatalog = AnyCatalog(id: catalogId, protocolVersion: .v10, components: [tableAPI, chartAPI])
}

extension A2UITable {
    /// 从官方渲染器解析好的节点取数据（rows 的数据绑定已解析）
    @MainActor
    public init?(node: Node) {
        self.init(columns: node.a2uiValue(for: "columns"), rows: node.a2uiValue(for: "rows"))
    }
}

extension A2UIChart {
    /// 从官方渲染器解析好的节点取数据（title / chartData 的数据绑定已解析）
    @MainActor
    public init?(node: Node) {
        self.init(type: node.a2uiValue(for: "type"), title: node.a2uiValue(for: "title"), data: node.a2uiValue(for: "chartData"))
    }
}

extension Node {
    /// 属性的当前值（数据绑定已解析）转成 A2UIValue
    @MainActor
    fileprivate func a2uiValue(for key: String) -> A2UIValue? {
        properties[key].flatMap(A2UIValue.init(resolved:))
    }
}

extension A2UIValue {
    /// 官方渲染器的解析结果（嵌套数组 / 对象 / 绑定 / 原始 JSON）逐层转成 A2UIValue
    fileprivate init?(resolved: any Resolved) {
        switch resolved {
        case let text as String: self = .string(text)
        case let number as Int: self = .int(number)
        case let number as Double: self = .double(number)
        case let flag as Bool: self = .bool(flag)
        case let array as ResolvedArray: self = .array(array.elements.compactMap(A2UIValue.init(resolved:)))
        case let object as ResolvedDictionary: self = .object(object.storage.compactMapValues(A2UIValue.init(resolved:)))
        case let binding as DataBinding<String>:
            guard let text = binding.value else { return nil }
            self = .string(text)
        case let binding as DataBinding<JSONValue>:
            guard let json = binding.value else { return nil }
            self.init(resolved: json)
        case let json as JSONValue:
            guard let data = try? JSONEncoder().encode(json),
                  let value = try? JSONDecoder().decode(A2UIValue.self, from: data) else { return nil }
            self = value
        default: return nil
        }
    }
}
#endif

/// 表格的展示数据：列定义 + 按列顺序排好的单元格文本（各端渲染与飞书翻译共用）
public struct A2UITable: Equatable, Sendable {
    /// 列内对齐
    public enum Alignment: String, Sendable {
        case start, center, end
    }

    public struct Column: Equatable, Sendable {
        public let key: String
        public let label: String
        public let alignment: Alignment
    }

    public let columns: [Column]
    public let rows: [[String]]

    /// 由已解析绑定的 columns / rows 构造；列为空时返回 nil
    public init?(columns: A2UIValue?, rows: A2UIValue?) {
        guard case .array(let rawColumns)? = columns else { return nil }
        let parsed: [Column] = rawColumns.compactMap {
            guard case .object(let column) = $0, case .string(let key)? = column["key"] else { return nil }
            let label = column["label"]?.displayText ?? key
            let alignment = column["align"]?.displayText.flatMap(Alignment.init(rawValue:)) ?? .start
            return Column(key: key, label: label, alignment: alignment)
        }
        guard !parsed.isEmpty else { return nil }
        self.columns = parsed
        guard case .array(let rawRows)? = rows else {
            self.rows = []
            return
        }
        self.rows = rawRows.compactMap {
            guard case .object(let row) = $0 else { return nil }
            return parsed.map { row[$0.key]?.displayText ?? "" }
        }
    }
}

/// 图表的展示数据（各端渲染与飞书翻译共用）
public struct A2UIChart: Equatable, Sendable {
    /// 图表类型
    public enum Kind: String, Sendable {
        case bar, line, pie
    }

    public struct Point: Equatable, Sendable {
        public let label: String
        public let value: Double
        /// 同一系列的点连成一条线或一组柱；nil 为单系列
        public let series: String?

        public init(label: String, value: Double, series: String?) {
            self.label = label
            self.value = value
            self.series = series
        }
    }

    public let kind: Kind
    public let title: String?
    public let points: [Point]

    /// 由已解析绑定的 type / title / chartData 构造；类型不认识时返回 nil，缺 label 或 value 的点跳过
    public init?(type: A2UIValue?, title: A2UIValue?, data: A2UIValue?) {
        guard let kind = type?.displayText.flatMap(Kind.init(rawValue:)) else { return nil }
        self.kind = kind
        self.title = title?.displayText.flatMap { $0.isEmpty ? nil : $0 }
        guard case .array(let items)? = data else {
            self.points = []
            return
        }
        self.points = items.compactMap {
            guard case .object(let item) = $0,
                  let label = item["label"]?.displayText,
                  let value = item["value"]?.numberValue else { return nil }
            return Point(label: label, value: value, series: item["series"]?.displayText)
        }
    }
}

extension A2UIValue {
    /// 单元格与标签的展示文本：整数值的小数不带 .0
    var displayText: String? {
        switch self {
        case .string(let text): return text
        case .int(let number): return String(number)
        case .double(let number):
            return number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case .bool(let flag): return flag ? "true" : "false"
        default: return nil
        }
    }

    /// 数值（字符串形式的数字也认）
    var numberValue: Double? {
        switch self {
        case .int(let number): return Double(number)
        case .double(let number): return number
        case .string(let text): return Double(text)
        default: return nil
        }
    }
}
