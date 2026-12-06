import Foundation
import LuluBotCore

/// 将 A2UI v1.0 BasicCatalog 卡片（BotSurface）转译为飞书 Card JSON 2.0
public enum A2UIFeishuTranslator {
    /// 飞书交互卡片协议版本
    public static let schemaVersion = "2.0"
    /// 回调 value 键：对应 LuluBot BotSurface ID
    public static let callbackKeySurfaceId = "lulubot_surface_id"
    /// 回调 value 键：所属 Bot ID
    public static let callbackKeyBotId = "lulubot_bot_id"
    /// 回调 value 键：用户触发的动作名称
    public static let callbackKeyAction = "lulubot_action"
    /// 回调 value 键：卡片交互模式（blocking / interactive）
    public static let callbackKeyMode = "lulubot_mode"
    /// 回调 value 键：按钮附带的静态上下文载荷
    public static let callbackKeyContext = "lulubot_context"
    /// 自动包装表单容器的默认名称
    public static let formName = "lulubot_form"

    /// 触发飞书 form 容器自动包装的输入控件类型集合
    private static let inputComponentTypes: Set<String> = [
        "TextField", "CheckBox", "ChoicePicker", "DateTimeInput"
    ]
    /// 根组件固定标识
    private static let rootComponentId = "root"
    /// 飞书表格每页行数（超出分页）
    private static let tablePageSize = 10

    /// 将 BotSurface 转译为飞书 Card JSON 2.0 字典（可选传入已上传的本地图片「原始 url -> image_key」映射）
    public static func translateToObject(
        _ surface: BotSurface,
        resolvedImageKeys: [String: String] = [:]
    ) -> [String: Any] {
        let componentsById = Dictionary(
            surface.components.compactMap { comp -> (String, [String: A2UIValue])? in
                guard case .string(let id) = comp["id"], !id.isEmpty else { return nil }
                return (id, comp)
            },
            uniquingKeysWith: { _, latest in latest }
        )

        let isReadOnly = surface.status != .active
        let dataModel = surface.data ?? [:]
        let scan = scanTree(rootId: rootComponentId, componentsById: componentsById)
        let shouldWrapForm = !isReadOnly && scan.hasInputs
        let submitButtonId = shouldWrapForm ? scan.submitButtonId : nil

        var context = TranslationContext(
            surface: surface,
            componentsById: componentsById,
            dataModel: dataModel,
            isReadOnly: isReadOnly,
            submitButtonId: submitButtonId,
            resolvedImageKeys: resolvedImageKeys
        )

        var elements = context.translateComponent(id: rootComponentId, insideColumnSet: false)

        if isReadOnly {
            if !elements.isEmpty {
                elements.append(["tag": "hr"])
            }
            let statusText: String
            switch surface.status {
            case .resolved:
                if let actionName = surface.lastAction?.name, !actionName.isEmpty {
                    statusText = "✅ 已提交（\(actionName)）"
                } else {
                    statusText = "✅ 已提交"
                }
            case .dismissed:
                statusText = "已取消"
            case .active:
                statusText = ""
            }
            if !statusText.isEmpty {
                elements.append([
                    "tag": "markdown",
                    "content": statusText
                ])
            }
        }

        var bodyElements: [[String: Any]]
        if shouldWrapForm {
            bodyElements = [[
                "tag": "form",
                "name": formName,
                "elements": elements
            ]]
        } else {
            bodyElements = elements
        }
        // 任务回复结论并进卡片：放在最上面，与桌面端「结论在上、卡片在下」一致
        if let replyText = surface.imReplyText?.trimmingCharacters(in: .whitespacesAndNewlines), !replyText.isEmpty {
            bodyElements = [["tag": "markdown", "content": replyText], ["tag": "hr"]] + bodyElements
        }

        var card: [String: Any] = [
            "schema": schemaVersion,
            "config": [
                "wide_screen_mode": true,
                "update_multi": true
            ],
            "body": [
                "elements": bodyElements
            ]
        ]

        if let title = surface.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            let template: String
            switch surface.status {
            case .active: template = "blue"
            case .resolved: template = "green"
            case .dismissed: template = "grey"
            }
            card["header"] = [
                "title": [
                    "tag": "plain_text",
                    "content": title
                ],
                "template": template
            ]
        }

        return card
    }

    /// 将 BotSurface 转译为飞书 Card JSON 2.0 Data
    public static func translateToData(
        _ surface: BotSurface,
        resolvedImageKeys: [String: String] = [:]
    ) throws -> Data {
        let object = translateToObject(surface, resolvedImageKeys: resolvedImageKeys)
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// 将 BotSurface 转译为飞书 Card JSON 2.0 字符串
    public static func translateToJSON(
        _ surface: BotSurface,
        resolvedImageKeys: [String: String] = [:]
    ) throws -> String {
        let data = try translateToData(surface, resolvedImageKeys: resolvedImageKeys)
        return String(decoding: data, as: UTF8.self)
    }

    /// 提取 BotSurface 中所有 Image 组件解析后的原始 url 字符串（支持 @path 数据绑定）
    public static func extractImageURLs(from surface: BotSurface) -> [String] {
        let dataModel = surface.data ?? [:]
        var urls: [String] = []
        for comp in surface.components {
            guard case .string(let type) = comp["component"], type == "Image" else { continue }
            guard let raw = resolveStringValue(comp["url"], in: dataModel)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !raw.isEmpty else { continue }
            urls.append(raw)
        }
        return urls
    }

    // MARK: - 树预扫描

    private struct TreeScanResult {
        var hasInputs = false
        var primaryActionButtonId: String?
        var firstActionButtonId: String?

        var submitButtonId: String? {
            primaryActionButtonId ?? firstActionButtonId
        }
    }

    private static func scanTree(
        rootId: String,
        componentsById: [String: [String: A2UIValue]]
    ) -> TreeScanResult {
        var result = TreeScanResult()
        var visited: Set<String> = []
        scanNode(id: rootId, componentsById: componentsById, visited: &visited, result: &result)
        return result
    }

    private static func scanNode(
        id: String,
        componentsById: [String: [String: A2UIValue]],
        visited: inout Set<String>,
        result: inout TreeScanResult
    ) {
        guard visited.insert(id).inserted, let comp = componentsById[id] else { return }
        guard case .string(let type) = comp["component"] else { return }

        if inputComponentTypes.contains(type) {
            result.hasInputs = true
        }
        if type == "Button", extractActionName(from: comp) != nil {
            if result.firstActionButtonId == nil {
                result.firstActionButtonId = id
            }
            if case .string(let variant) = comp["variant"], variant == "primary",
               result.primaryActionButtonId == nil {
                result.primaryActionButtonId = id
            }
        }

        for childId in childIds(of: comp) {
            scanNode(id: childId, componentsById: componentsById, visited: &visited, result: &result)
        }
    }

    // MARK: - 递归转译上下文

    private struct TranslationContext {
        let surface: BotSurface
        let componentsById: [String: [String: A2UIValue]]
        let dataModel: [String: A2UIValue]
        let isReadOnly: Bool
        let submitButtonId: String?
        let resolvedImageKeys: [String: String]
        var visited: Set<String> = []

        mutating func translateComponent(id: String, insideColumnSet: Bool) -> [[String: Any]] {
            guard visited.insert(id).inserted, let comp = componentsById[id] else { return [] }
            guard case .string(let type) = comp["component"] else { return [] }

            switch type {
            case "Text":
                return translateText(comp)
            case "Divider":
                return [["tag": "hr"]]
            case "Column":
                return translateColumn(comp, insideColumnSet: insideColumnSet)
            case "Row":
                return translateRow(comp, insideColumnSet: insideColumnSet)
            case "Card":
                return translateCard(comp, insideColumnSet: insideColumnSet)
            case "Image":
                return translateImage(comp)
            case "TextField":
                return translateTextField(comp, id: id)
            case "CheckBox":
                return translateCheckBox(comp, id: id)
            case "ChoicePicker":
                return translateChoicePicker(comp, id: id)
            case "DateTimeInput":
                return translateDateTimeInput(comp, id: id)
            case "Button":
                return translateButton(comp, id: id)
            case LuluA2UIExtensions.table:
                return translateTable(comp)
            case LuluA2UIExtensions.chart:
                return translateChart(comp)
            default:
                return []
            }
        }

        private func translateText(_ comp: [String: A2UIValue]) -> [[String: Any]] {
            let text = resolveString(comp["text"]) ?? ""
            guard !text.isEmpty else { return [] }
            let variant = resolveString(comp["variant"])
            let content: String
            switch variant {
            case "h1": content = "# \(text)"
            case "h2": content = "## \(text)"
            case "h3": content = "### \(text)"
            case "h4": content = "#### \(text)"
            case "h5": content = "##### \(text)"
            case "caption": content = "<font color='grey'>\(text)</font>"
            default: content = text
            }
            return [["tag": "markdown", "content": content]]
        }

        private mutating func translateColumn(_ comp: [String: A2UIValue], insideColumnSet: Bool) -> [[String: Any]] {
            var result: [[String: Any]] = []
            for childId in childIds(of: comp) {
                result.append(contentsOf: translateComponent(id: childId, insideColumnSet: insideColumnSet))
            }
            return result
        }

        private mutating func translateRow(_ comp: [String: A2UIValue], insideColumnSet: Bool) -> [[String: Any]] {
            let children = childIds(of: comp)
            guard !children.isEmpty else { return [] }
            // 飞书 Card 2.0 不支持 column_set 嵌套，嵌套时降级为纵向平铺
            if insideColumnSet {
                return translateColumn(comp, insideColumnSet: true)
            }
            var columns: [[String: Any]] = []
            for childId in children {
                let childElements = translateComponent(id: childId, insideColumnSet: true)
                guard !childElements.isEmpty else { continue }
                columns.append([
                    "tag": "column",
                    "width": "weighted",
                    "weight": 1,
                    "elements": childElements
                ])
            }
            guard !columns.isEmpty else { return [] }
            return [[
                "tag": "column_set",
                "flex_mode": "none",
                "columns": columns
            ]]
        }

        private mutating func translateCard(_ comp: [String: A2UIValue], insideColumnSet: Bool) -> [[String: Any]] {
            var result: [[String: Any]] = []
            for childId in childIds(of: comp) {
                result.append(contentsOf: translateComponent(id: childId, insideColumnSet: insideColumnSet))
            }
            return result
        }

        private func translateImage(_ comp: [String: A2UIValue]) -> [[String: Any]] {
            let rawURL = resolveString(comp["url"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !rawURL.isEmpty else { return [] }
            let url = resolvedImageKeys[rawURL] ?? rawURL
            let alt = resolveString(comp["alt"]) ?? ""
            if url.hasPrefix("img_") {
                return [[
                    "tag": "img",
                    "img_key": url,
                    "alt": [
                        "tag": "plain_text",
                        "content": alt
                    ]
                ]]
            }
            let linkTitle = alt.isEmpty ? "查看图片" : alt
            return [[
                "tag": "markdown",
                "content": "[\(linkTitle)](\(url))"
            ]]
        }

        private func translateTextField(_ comp: [String: A2UIValue], id: String) -> [[String: Any]] {
            let label = resolveString(comp["label"]) ?? ""
            let value = resolveString(comp["value"] ?? comp["text"]) ?? ""
            if isReadOnly {
                let display = value.isEmpty ? "（未填写）" : value
                let content = label.isEmpty ? display : "**\(label)**：\(display)"
                return [["tag": "markdown", "content": content]]
            }
            let name = fieldName(for: comp, valueKey: comp["value"] != nil ? "value" : "text", fallbackId: id)
            let variant = resolveString(comp["variant"])
            let placeholder = resolveString(comp["placeholder"])
                ?? (label.isEmpty ? "请输入" : "请输入\(label)")

            var element: [String: Any] = [
                "tag": "input",
                "name": name,
                "input_type": variant == "longText" ? "multiline_text" : "text",
                "placeholder": [
                    "tag": "plain_text",
                    "content": placeholder
                ]
            ]
            if !label.isEmpty {
                element["label"] = [
                    "tag": "plain_text",
                    "content": label
                ]
            }
            if !value.isEmpty {
                element["default_value"] = value
            }
            return [element]
        }

        private func translateCheckBox(_ comp: [String: A2UIValue], id: String) -> [[String: Any]] {
            let label = resolveString(comp["label"]) ?? ""
            let checked = resolveBool(comp["value"]) ?? false
            if isReadOnly {
                let mark = checked ? "☑" : "☐"
                return [["tag": "markdown", "content": "\(mark) \(label)"]]
            }
            let name = fieldName(for: comp, valueKey: "value", fallbackId: id)
            return [[
                "tag": "checker",
                "name": name,
                "checked": checked,
                "text": [
                    "tag": "plain_text",
                    "content": label
                ]
            ]]
        }

        private func translateChoicePicker(_ comp: [String: A2UIValue], id: String) -> [[String: Any]] {
            let label = resolveString(comp["label"]) ?? ""
            let variant = resolveString(comp["variant"]) ?? "mutuallyExclusive"
            let isMulti = variant == "multipleSelection"
            let options = extractOptions(from: comp["options"])
            let selected = resolveStringArray(comp["value"])

            if isReadOnly {
                let labelByValue = Dictionary(uniqueKeysWithValues: options.map { ($0.value, $0.label) })
                let displayValues = selected.map { labelByValue[$0] ?? $0 }
                let joined = displayValues.isEmpty ? "（未选择）" : displayValues.joined(separator: "、")
                let content = label.isEmpty ? joined : "**\(label)**：\(joined)"
                return [["tag": "markdown", "content": content]]
            }

            let name = fieldName(for: comp, valueKey: "value", fallbackId: id)
            let feishuOptions: [[String: Any]] = options.map { option in
                [
                    "text": [
                        "tag": "plain_text",
                        "content": option.label
                    ],
                    "value": option.value
                ]
            }

            var result: [[String: Any]] = []
            if !label.isEmpty {
                result.append(["tag": "markdown", "content": "**\(label)**"])
            }

            var picker: [String: Any] = [
                "tag": isMulti ? "multi_select_static" : "select_static",
                "name": name,
                "placeholder": [
                    "tag": "plain_text",
                    "content": label.isEmpty ? "请选择" : "请选择\(label)"
                ],
                "options": feishuOptions
            ]
            if isMulti {
                if !selected.isEmpty {
                    picker["selected_values"] = selected
                }
            } else if let first = selected.first {
                picker["initial_option"] = first
            }
            result.append(picker)
            return result
        }

        private func translateDateTimeInput(_ comp: [String: A2UIValue], id: String) -> [[String: Any]] {
            let label = resolveString(comp["label"]) ?? ""
            let value = resolveString(comp["value"]) ?? ""
            let enableDate = resolveBool(comp["enableDate"]) ?? true
            let enableTime = resolveBool(comp["enableTime"]) ?? false

            if isReadOnly {
                let display = value.isEmpty ? "（未选择）" : value
                let content = label.isEmpty ? display : "**\(label)**：\(display)"
                return [["tag": "markdown", "content": content]]
            }

            let name = fieldName(for: comp, valueKey: "value", fallbackId: id)
            var result: [[String: Any]] = []
            if !label.isEmpty {
                result.append(["tag": "markdown", "content": "**\(label)**"])
            }

            let tag: String
            let initialKey: String
            if enableDate && enableTime {
                tag = "picker_datetime"
                initialKey = "initial_datetime"
            } else if !enableDate && enableTime {
                tag = "picker_time"
                initialKey = "initial_time"
            } else {
                tag = "date_picker"
                initialKey = "initial_date"
            }

            var picker: [String: Any] = [
                "tag": tag,
                "name": name,
                "placeholder": [
                    "tag": "plain_text",
                    "content": label.isEmpty ? "请选择时间" : "请选择\(label)"
                ]
            ]
            if !value.isEmpty {
                picker[initialKey] = value
            }
            result.append(picker)
            return result
        }

        private func translateButton(_ comp: [String: A2UIValue], id: String) -> [[String: Any]] {
            if isReadOnly { return [] }

            let buttonLabel = resolveButtonLabel(comp) ?? extractActionName(from: comp) ?? "确定"
            let actionName = extractActionName(from: comp) ?? id
            let variant = resolveString(comp["variant"])
            let buttonType: String
            switch variant {
            case "primary": buttonType = "primary"
            case "danger", "destructive": buttonType = "danger"
            default: buttonType = "default"
            }

            var callbackValue: [String: Any] = [
                A2UIFeishuTranslator.callbackKeySurfaceId: surface.id,
                A2UIFeishuTranslator.callbackKeyBotId: surface.botId,
                A2UIFeishuTranslator.callbackKeyAction: actionName,
                A2UIFeishuTranslator.callbackKeyMode: surface.mode.rawValue
            ]
            if let staticContext = extractStaticContext(from: comp), !staticContext.isEmpty {
                callbackValue[A2UIFeishuTranslator.callbackKeyContext] = staticContext
            }

            var button: [String: Any] = [
                "tag": "button",
                "text": [
                    "tag": "plain_text",
                    "content": buttonLabel
                ],
                "type": buttonType,
                "behaviors": [
                    [
                        "type": "callback",
                        "value": callbackValue
                    ]
                ]
            ]
            if id == submitButtonId {
                button["form_action_type"] = "submit"
                button["name"] = "submit_\(id)"
            }
            return [button]
        }

        /// 表格 → 飞书 table：列名按顺序编号为 c0、c1…（Agent 给的 key 可能不是合法字段名），单元格一律按文本展示
        private func translateTable(_ comp: [String: A2UIValue]) -> [[String: Any]] {
            guard let table = A2UITable(columns: resolveValue(comp["columns"]), rows: resolveValue(comp["rows"])) else { return [] }
            let columns: [[String: Any]] = table.columns.enumerated().map { index, column in
                [
                    "name": "c\(index)",
                    "display_name": column.label,
                    "data_type": "text",
                    "horizontal_align": column.alignment.feishuAlign
                ]
            }
            let rows: [[String: Any]] = table.rows.map { cells in
                Dictionary(uniqueKeysWithValues: cells.enumerated().map { ("c\($0.offset)", $0.element as Any) })
            }
            return [[
                "tag": "table",
                "page_size": A2UIFeishuTranslator.tablePageSize,
                "header_style": ["bold": true, "background_style": "grey"],
                "columns": columns,
                "rows": rows
            ]]
        }

        /// 图表 → 飞书 chart（VChart 规格）：多系列时柱状按系列分组、折线按系列分线
        private func translateChart(_ comp: [String: A2UIValue]) -> [[String: Any]] {
            guard let chart = A2UIChart(type: resolveValue(comp["type"]), title: resolveValue(comp["title"]), data: resolveValue(comp["chartData"])),
                  !chart.points.isEmpty else { return [] }
            let hasSeries = chart.points.contains { $0.series != nil }
            let values: [[String: Any]] = chart.points.map { point in
                var value: [String: Any] = ["label": point.label, "value": point.value]
                if let series = point.series { value["series"] = series }
                return value
            }
            var spec: [String: Any] = ["type": chart.kind.rawValue, "data": ["values": values]]
            switch chart.kind {
            case .pie:
                spec["categoryField"] = "label"
                spec["valueField"] = "value"
                spec["legends"] = ["visible": true]
            case .bar, .line:
                spec["xField"] = hasSeries && chart.kind == .bar ? ["label", "series"] : "label"
                spec["yField"] = "value"
                if hasSeries {
                    spec["seriesField"] = "series"
                    spec["legends"] = ["visible": true]
                }
            }
            if let title = chart.title { spec["title"] = ["text": title] }
            return [["tag": "chart", "chart_spec": spec]]
        }

        // MARK: - 值解析与绑定辅助

        private func resolveValue(_ value: A2UIValue?) -> A2UIValue? {
            guard let value else { return nil }
            if case .object(let dict) = value,
               case .string(let path) = dict["@path"] {
                return lookupPath(path, in: dataModel)
            }
            return value
        }

        private func resolveString(_ value: A2UIValue?) -> String? {
            guard let resolved = resolveValue(value) else { return nil }
            switch resolved {
            case .string(let s): return s
            case .int(let n): return String(n)
            case .double(let d): return String(d)
            case .bool(let b): return b ? "true" : "false"
            default: return nil
            }
        }

        private func resolveBool(_ value: A2UIValue?) -> Bool? {
            guard let resolved = resolveValue(value) else { return nil }
            switch resolved {
            case .bool(let b): return b
            case .string(let s): return (s as NSString).boolValue
            default: return nil
            }
        }

        private func resolveStringArray(_ value: A2UIValue?) -> [String] {
            guard let resolved = resolveValue(value) else { return [] }
            switch resolved {
            case .array(let items):
                return items.compactMap { item in
                    switch item {
                    case .string(let s): return s
                    case .int(let n): return String(n)
                    case .double(let d): return String(d)
                    case .bool(let b): return b ? "true" : "false"
                    default: return nil
                    }
                }
            case .string(let s) where !s.isEmpty:
                return [s]
            default:
                return []
            }
        }

        private func resolveButtonLabel(_ comp: [String: A2UIValue]) -> String? {
            if case .string(let childId) = comp["child"],
               let childComp = componentsById[childId],
               let text = resolveString(childComp["text"]),
               !text.isEmpty {
                return text
            }
            if let label = resolveString(comp["label"]), !label.isEmpty {
                return label
            }
            return nil
        }

        private func extractOptions(from value: A2UIValue?) -> [(label: String, value: String)] {
            guard case .array(let items) = value else { return [] }
            return items.compactMap { item in
                guard case .object(let dict) = item else { return nil }
                let optValue = resolveString(dict["value"]) ?? ""
                guard !optValue.isEmpty else { return nil }
                let optLabel = resolveString(dict["label"]) ?? optValue
                return (label: optLabel, value: optValue)
            }
        }

        private func extractStaticContext(from comp: [String: A2UIValue]) -> [String: Any]? {
            guard case .object(let actionObj) = comp["action"] else { return nil }
            let rawContext: [String: A2UIValue]?
            if case .object(let eventObj) = actionObj["event"],
               case .object(let ctx) = eventObj["context"] {
                rawContext = ctx
            } else if case .object(let ctx) = actionObj["context"] {
                rawContext = ctx
            } else {
                rawContext = nil
            }
            guard let rawContext, !rawContext.isEmpty else { return nil }
            var resolved: [String: Any] = [:]
            for (k, v) in rawContext {
                if let val = resolveValue(v), let foundation = Self.toFoundationObject(val) {
                    resolved[k] = foundation
                }
            }
            return resolved
        }

        private func fieldName(for comp: [String: A2UIValue], valueKey: String, fallbackId: String) -> String {
            if case .object(let dict) = comp[valueKey],
               case .string(let path) = dict["@path"] {
                let normalized = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !normalized.isEmpty {
                    return normalized
                }
            }
            return fallbackId
        }

        private func lookupPath(_ path: String, in root: [String: A2UIValue]) -> A2UIValue? {
            let segments = path.split(separator: "/").map(String.init)
            guard !segments.isEmpty else { return .object(root) }
            var current: A2UIValue = .object(root)
            for segment in segments {
                guard case .object(let dict) = current, let next = dict[segment] else {
                    return nil
                }
                current = next
            }
            return current
        }

        private static func toFoundationObject(_ value: A2UIValue) -> Any? {
            switch value {
            case .null: return nil
            case .bool(let b): return b
            case .int(let n): return n
            case .double(let d): return d
            case .string(let s): return s
            case .array(let items): return items.compactMap { toFoundationObject($0) }
            case .object(let dict):
                var out: [String: Any] = [:]
                for (k, v) in dict {
                    if let converted = toFoundationObject(v) {
                        out[k] = converted
                    }
                }
                return out
            }
        }
    }

    // MARK: - 组件结构辅助

    private static func resolveStringValue(_ value: A2UIValue?, in dataModel: [String: A2UIValue]) -> String? {
        guard let value else { return nil }
        let resolved: A2UIValue?
        if case .object(let dict) = value,
           case .string(let path) = dict["@path"] {
            let segments = path.split(separator: "/").map(String.init)
            if segments.isEmpty {
                resolved = .object(dataModel)
            } else {
                var current: A2UIValue = .object(dataModel)
                var found = true
                for segment in segments {
                    guard case .object(let nextDict) = current, let next = nextDict[segment] else {
                        found = false
                        break
                    }
                    current = next
                }
                resolved = found ? current : nil
            }
        } else {
            resolved = value
        }
        guard let resolved else { return nil }
        switch resolved {
        case .string(let s): return s
        case .int(let n): return String(n)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    private static func childIds(of comp: [String: A2UIValue]) -> [String] {
        var ids: [String] = []
        if case .string(let single) = comp["child"], !single.isEmpty {
            ids.append(single)
        }
        if case .array(let list) = comp["children"] {
            for item in list {
                if case .string(let id) = item, !id.isEmpty {
                    ids.append(id)
                }
            }
        } else if case .object(let dict) = comp["children"],
                  case .array(let explicitList) = dict["explicitList"] {
            for item in explicitList {
                if case .string(let id) = item, !id.isEmpty {
                    ids.append(id)
                }
            }
        }
        return ids
    }

    private static func extractActionName(from comp: [String: A2UIValue]) -> String? {
        guard case .object(let actionObj) = comp["action"] else { return nil }
        if case .object(let eventObj) = actionObj["event"],
           case .string(let name) = eventObj["name"], !name.isEmpty {
            return name
        }
        if case .string(let name) = actionObj["name"], !name.isEmpty {
            return name
        }
        return nil
    }
}

private extension A2UITable.Alignment {
    /// 飞书表格列的水平对齐取值
    var feishuAlign: String {
        switch self {
        case .start: return "left"
        case .center: return "center"
        case .end: return "right"
        }
    }
}
