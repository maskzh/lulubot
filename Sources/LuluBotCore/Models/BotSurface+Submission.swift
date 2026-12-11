import Foundation

/// 卡片提交内容里的一项（标题为空时只显示内容，如点了哪个按钮）
public struct SurfaceSubmittedField: Equatable, Sendable {
    public let label: String?
    public let value: String

    public init(label: String?, value: String) {
        self.label = label
        self.value = value
    }
}

public extension BotSurface {
    /// 用户提交的内容（对话里已提交卡片直接展示，不必点开看）：
    /// 输入控件按出现顺序列出「标题：值」，选择题显示选项文字、勾选框显示是 / 否、空文本不列；
    /// 没有输入控件时列出用户点的按钮。已取消或未提交时为空。
    var submissionSummary: [SurfaceSubmittedField] {
        guard status != .dismissed, let action = lastAction else { return [] }
        let values = action.data ?? data ?? [:]
        let byId = Dictionary(components.compactMap { comp in comp.stringValue("id").map { ($0, comp) } }, uniquingKeysWith: { first, _ in first })
        let fields = components.compactMap { Self.submittedField($0, values: values) }
        if !fields.isEmpty { return fields }
        let pressed = components.first { comp in
            comp.stringValue("component") == "Button" && Self.eventName(of: comp) == action.name
        }
        guard let childId = pressed?.stringValue("child"), let text = byId[childId]?.stringValue("text"), !text.isEmpty else { return [] }
        return [SurfaceSubmittedField(label: nil, value: text)]
    }

    private static func submittedField(_ comp: [String: A2UIValue], values: [String: A2UIValue]) -> SurfaceSubmittedField? {
        guard let kind = comp.stringValue("component"),
              case .object(let binding)? = comp["value"],
              case .string(let path)? = binding["@path"],
              let value = lookup(path, in: values)
        else { return nil }
        let label = comp.stringValue("label")
        let text: String? = switch (kind, value) {
        case ("ChoicePicker", _):
            choiceText(value, options: comp["options"])
        case ("CheckBox", .bool(let on)):
            on ? L("是", "Yes") : L("否", "No")
        case (_, .string(let string)):
            string
        case (_, .int(let number)):
            String(number)
        case (_, .double(let number)):
            String(number)
        default:
            nil
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return SurfaceSubmittedField(label: label, value: text)
    }

    /// 选择题的值（单选为字符串、多选为数组）换成选项上显示的文字，多选用顿号连接
    private static func choiceText(_ value: A2UIValue, options: A2UIValue?) -> String {
        let picked: [String] = switch value {
        case .array(let items): items.compactMap { if case .string(let s) = $0 { s } else { nil } }
        case .string(let s): [s]
        default: []
        }
        var labels: [String: String] = [:]
        if case .array(let items)? = options {
            for case .object(let option) in items {
                if let value = option.stringValue("value") { labels[value] = option.stringValue("label") ?? value }
            }
        }
        return picked.map { labels[$0] ?? $0 }.joined(separator: L("、", ", "))
    }

    /// 按 `/a/b` 形式的数据路径取值
    private static func lookup(_ path: String, in values: [String: A2UIValue]) -> A2UIValue? {
        let keys = path.split(separator: "/").map(String.init)
        guard let first = keys.first else { return nil }
        var current = values[first]
        for key in keys.dropFirst() {
            guard case .object(let object)? = current else { return nil }
            current = object[key]
        }
        return current
    }

    private static func eventName(of button: [String: A2UIValue]) -> String? {
        guard case .object(let action)? = button["action"], case .object(let event)? = action["event"] else { return nil }
        return event.stringValue("name")
    }
}

private extension Dictionary where Key == String, Value == A2UIValue {
    func stringValue(_ key: String) -> String? {
        if case .string(let value)? = self[key] { value } else { nil }
    }
}
