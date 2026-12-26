import Foundation
#if canImport(A2UICore)
import A2UICore
#endif

/// 通用可编解码的 A2UI JSON 值，用于在 BotSurface、MCP 参数与官方 A2UICore 之间无损传递载荷
public enum A2UIValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([A2UIValue])
    case object([String: A2UIValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([A2UIValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: A2UIValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "不支持的 JSON 值类型")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    /// 从 JSONSerialization 产生的 Foundation 对象转换（供 MCP JSON-RPC 参数解析使用）
    public init?(foundationObject: Any) {
        switch foundationObject {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            // JSON 布尔值的 objCType 为 "c"
            if String(cString: number.objCType) == "c" {
                self = .bool(number.boolValue)
            } else if number.doubleValue.rounded() == number.doubleValue,
                      let intVal = Int(exactly: number.doubleValue) {
                self = .int(intVal)
            } else {
                self = .double(number.doubleValue)
            }
        case let string as String:
            self = .string(string)
        case let array as [Any]:
            var result: [A2UIValue] = []
            result.reserveCapacity(array.count)
            for item in array {
                guard let converted = A2UIValue(foundationObject: item) else { return nil }
                result.append(converted)
            }
            self = .array(result)
        case let dict as [String: Any]:
            var result: [String: A2UIValue] = [:]
            result.reserveCapacity(dict.count)
            for (key, value) in dict {
                guard let converted = A2UIValue(foundationObject: value) else { return nil }
                result[key] = converted
            }
            self = .object(result)
        default:
            return nil
        }
    }

    /// 将任意 Encodable 对象桥接为 [String: A2UIValue]（用于从 A2UICore 的 JSONValue 无依赖转换）
    public static func decodeObject<T: Encodable>(from value: T) -> [String: A2UIValue]? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return try? JSONDecoder().decode([String: A2UIValue].self, from: data)
    }
}

/// 用户在 A2UI 卡片上触发的最近一次交互动作记录
public struct SurfaceActionRecord: Codable, Equatable, Sendable {
    public var name: String
    public var context: [String: A2UIValue]?
    public var data: [String: A2UIValue]?
    public var timestamp: Date

    public init(
        name: String,
        context: [String: A2UIValue]? = nil,
        data: [String: A2UIValue]? = nil,
        timestamp: Date = Date()
    ) {
        self.name = name
        self.context = context
        self.data = data
        self.timestamp = timestamp
    }
}

/// Bot 通过 render 渲染的 A2UI 交互卡片表面，持久化于 ~/.lulubot/surfaces.json
public struct BotSurface: Codable, Equatable, Sendable, Identifiable {
    /// 交互模式：blocking 阻塞等待用户作答，interactive 立即返回并在消息流中持续可交互
    public enum Mode: String, Codable, Equatable, Sendable {
        case blocking
        case interactive
    }

    /// 卡片生命周期状态
    public enum Status: String, Codable, Equatable, Sendable {
        case active
        case resolved
        case dismissed
    }

    /// A2UI 协议版本号（使用 v1.0 内联 components + dataModel 信封）
    public static let a2uiProtocolVersion = "1.0"

    public let id: String
    public let botId: String
    /// 所属话题 ID（旧记录为空时回退 Bot 默认话题）
    public var threadId: String?
    /// 卡片创建时所属话题的执行代次
    public var generation: Int?
    public var taskId: String?
    /// 外部 IM 渠道来源（为后续飞书等 IM 卡片映射预留）
    public var imSource: IMMessageSource?
    /// 对应外部 IM 渠道的卡片消息 ID（为后续原地更新预留）
    public var imMessageId: String?
    public var mode: Mode
    public var status: Status
    public var title: String?
    /// 标准 A2UI v1.0 组件数组（须包含 id="root" 根节点）
    public var components: [[String: A2UIValue]]
    /// 标准 A2UI 数据模型（可选）
    public var data: [String: A2UIValue]?
    public var lastAction: SurfaceActionRecord?
    /// 引用本卡片的任务回复结论：只用于 IM，飞书把它并进卡片顶部，不再单独发一条文字
    public var imReplyText: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        botId: String,
        threadId: String? = nil,
        generation: Int? = nil,
        taskId: String? = nil,
        imSource: IMMessageSource? = nil,
        imMessageId: String? = nil,
        mode: Mode = .interactive,
        status: Status = .active,
        title: String? = nil,
        components: [[String: A2UIValue]],
        data: [String: A2UIValue]? = nil,
        lastAction: SurfaceActionRecord? = nil,
        imReplyText: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.botId = botId
        self.threadId = threadId
        self.generation = generation
        self.taskId = taskId
        self.imSource = imSource
        self.imMessageId = imMessageId
        self.mode = mode
        self.status = status
        self.title = title
        self.components = components
        self.data = data
        self.lastAction = lastAction
        self.imReplyText = imReplyText
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        self.init(
            id: try c.decode(String.self, forKey: .id),
            botId: try c.decode(String.self, forKey: .botId),
            threadId: try c.decodeIfPresent(String.self, forKey: .threadId),
            generation: try c.decodeIfPresent(Int.self, forKey: .generation),
            taskId: try c.decodeIfPresent(String.self, forKey: .taskId),
            imSource: try c.decodeIfPresent(IMMessageSource.self, forKey: .imSource),
            imMessageId: try c.decodeIfPresent(String.self, forKey: .imMessageId),
            mode: try c.decodeIfPresent(Mode.self, forKey: .mode) ?? .interactive,
            status: try c.decodeIfPresent(Status.self, forKey: .status) ?? .active,
            title: try c.decodeIfPresent(String.self, forKey: .title),
            components: try c.decodeIfPresent([[String: A2UIValue]].self, forKey: .components) ?? [],
            data: try c.decodeIfPresent([String: A2UIValue].self, forKey: .data),
            lastAction: try c.decodeIfPresent(SurfaceActionRecord.self, forKey: .lastAction),
            imReplyText: try c.decodeIfPresent(String.self, forKey: .imReplyText),
            createdAt: createdAt,
            updatedAt: try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        )
    }

    /// 卡片所属会话（按话题寻址；旧卡片未带 threadId 时回退 Bot 默认话题）
    public var conversationId: String {
        if let threadId, !threadId.isEmpty { return threadId }
        return botId
    }

    /// A2UI v1.0 基础组件目录标识（同 `V10BasicCatalog.catalogURI`）
    public static let basicCatalogURI = "https://a2ui.org/specification/v1_0/catalogs/basic/catalog.json"

    /// 构造标准 A2UI v1.0 `createSurface` 线协议 JSON（校验与 SwiftUI 渲染共用）
    public static func makeCreateSurfaceEnvelopeData(
        surfaceId: String,
        components: [[String: A2UIValue]],
        data: [String: A2UIValue]?
    ) throws -> Data {
        var createSurface: [String: A2UIValue] = [
            "surfaceId": .string(surfaceId),
            "catalogId": .string(BotSurface.basicCatalogURI),
            "sendDataModel": .bool(true),
            "components": .array(droppingDuplicateChildren(components).map { .object($0) })
        ]
        if let data {
            createSurface["dataModel"] = .object(data)
        }
        let envelope: [String: A2UIValue] = [
            "version": .string(a2uiProtocolVersion),
            "createSurface": .object(createSurface)
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(envelope)
    }

    /// interactive 卡片已提交、Bot 还没重新渲染：卡片自身显示「已提交」作为交互反馈（Bot 重新 render 时清掉 lastAction）
    public var isAwaitingBot: Bool {
        mode == .interactive && status == .active && lastAction != nil
    }

    /// 把 `{"path": "/x"}` 写法的数据绑定统一成本渲染器认的 `{"@path": "/x"}`（A2UI 文档写的是 path，Bot 常照抄；
    /// 不统一时校验会拒绝，Bot 只好改传字面量，控件就无法编辑）
    public static func normalizingBindings(_ components: [[String: A2UIValue]]) -> [[String: A2UIValue]] {
        func normalize(_ value: A2UIValue) -> A2UIValue {
            switch value {
            case .object(let object):
                if object.count == 1, case .string(let path)? = object["path"] { return .object(["@path": .string(path)]) }
                return .object(object.mapValues(normalize))
            case .array(let items):
                return .array(items.map(normalize))
            default:
                return value
            }
        }
        return components.map { $0.mapValues(normalize) }
    }

    /// 去掉父容器 children 里对「已是某组件单个 child」的重复引用（Bot 常把 Button 的标签 Text 也列进 Column，
    /// 不去掉时同一段文字既是按钮标签又单独渲染一行）
    public static func droppingDuplicateChildren(_ components: [[String: A2UIValue]]) -> [[String: A2UIValue]] {
        let owned = Set(components.compactMap { component -> String? in
            guard case .string(let id)? = component["child"] else { return nil }
            return id
        })
        guard !owned.isEmpty else { return components }
        func filtered(_ list: [A2UIValue]) -> [A2UIValue] {
            list.filter { item in
                guard case .string(let id) = item else { return true }
                return !owned.contains(id)
            }
        }
        return components.map { component in
            var cleaned = component
            switch component["children"] {
            case .array(let list)?:
                cleaned["children"] = .array(filtered(list))
            case .object(var object)?:
                guard case .array(let list)? = object["explicitList"] else { return component }
                object["explicitList"] = .array(filtered(list))
                cleaned["children"] = .object(object)
            default:
                return component
            }
            return cleaned
        }
    }

    /// 任务回复要并进的 IM 卡片：回复引用的、发往同一 IM 会话的最后一张；没有时为 nil（回复单独发）
    public static func imReplyCard(for task: DispatchTask, in surfaces: [BotSurface]) -> BotSurface? {
        guard let source = task.imSource, let ids = task.reply?.surfaceIds else { return nil }
        return ids.reversed().lazy
            .compactMap { id in surfaces.first { $0.id == id } }
            .first { $0.imSource?.channelId == source.channelId && $0.imSource?.chatId == source.chatId }
    }

    /// 给漏标 `"@catalogId"` 的扩展组件（Table / Chart）补上扩展组件库标识（不补时校验只会报「基础库里没有该组件」，Bot 难以自行改对）
    public static func taggingExtensionComponents(_ components: [[String: A2UIValue]]) -> [[String: A2UIValue]] {
        let extensionNames: Set<String> = [LuluA2UIExtensions.table, LuluA2UIExtensions.chart]
        return components.map { component in
            guard component["@catalogId"] == nil,
                  case .string(let name)? = component["component"], extensionNames.contains(name) else { return component }
            var tagged = component
            tagged["@catalogId"] = .string(LuluA2UIExtensions.catalogId)
            return tagged
        }
    }

    /// 构造当前 Surface 对应的标准 A2UI v1.0 `createSurface` 线协议 JSON
    public func makeCreateSurfaceEnvelopeData() throws -> Data {
        try Self.makeCreateSurfaceEnvelopeData(surfaceId: id, components: components, data: data)
    }
}

#if canImport(A2UICore)
extension RendererError {
    /// 提取适合界面展示的可读错误信息
    public var readableMessage: String {
        switch self {
        case .validationFailed(let detail):
            return detail.path.isEmpty ? detail.message : "[\(detail.path)] \(detail.message)"
        case .generic(let detail):
            return detail.code.isEmpty ? detail.message : "[\(detail.code)] \(detail.message)"
        }
    }
}
#endif
