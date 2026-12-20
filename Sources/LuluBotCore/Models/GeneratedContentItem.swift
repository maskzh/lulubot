import Foundation

/// 生成内容类型常量：kind 按开放字符串处理，新增类型只需约定新的标识即可复用统一模型与页面。
public enum GeneratedContentKind {
    /// 网页（沙箱托管的可交互网页）
    public static let web = "web"
    /// 图片
    public static let image = "image"
    /// 视频
    public static let video = "video"
}

/// 生成内容来源信息（生成工具、完整提示词与可选模型）
public struct GeneratedContentSource: Codable, Equatable, Hashable, Sendable {
    public var type: String
    public var tool: String?
    public var prompt: String?
    public var model: String?

    public init(type: String, tool: String? = nil, prompt: String? = nil, model: String? = nil) {
        self.type = type
        self.tool = tool
        self.prompt = prompt
        self.model = model
    }
}

/// 单个版本快照的元信息（所有内容类型通用的基础字段 + 媒体可选信息）
public struct GeneratedContentVersion: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let createdAt: Date
    public let entryFile: String
    public let fileCount: Int
    public let totalBytes: Int
    public let mimeType: String?
    public let width: Int?
    public let height: Int?
    public let durationMs: Int?

    public init(
        version: Int,
        createdAt: Date = Date(),
        entryFile: String = "index.html",
        fileCount: Int,
        totalBytes: Int,
        mimeType: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        durationMs: Int? = nil
    ) {
        self.version = version
        self.createdAt = createdAt
        self.entryFile = entryFile
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.durationMs = durationMs
    }
}

/// 持久化在 `<LULUBOT_HOME>/generated-content/<id>/meta.json` 的统一生成内容元数据
public struct GeneratedContentMeta: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public var kind: String
    public var title: String
    public var description: String?
    public var botId: String?
    public var botName: String?
    public var source: GeneratedContentSource?
    public var currentVersion: Int
    public var versions: [GeneratedContentVersion]
    public let createdAt: Date
    public var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, description, botId, botName, source, currentVersion, versions, createdAt, updatedAt
    }

    public init(
        id: String,
        kind: String = GeneratedContentKind.web,
        title: String,
        description: String? = nil,
        botId: String? = nil,
        botName: String? = nil,
        source: GeneratedContentSource? = nil,
        currentVersion: Int,
        versions: [GeneratedContentVersion],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.description = description
        self.botId = botId
        self.botName = botName
        self.source = source
        self.currentVersion = currentVersion
        self.versions = versions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// 容错解码：旧 meta 缺少 kind 时按网页处理，未知 kind 原样保留
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? GeneratedContentKind.web
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description)
        botId = try c.decodeIfPresent(String.self, forKey: .botId)
        botName = try c.decodeIfPresent(String.self, forKey: .botName)
        source = try c.decodeIfPresent(GeneratedContentSource.self, forKey: .source)
        currentVersion = try c.decodeIfPresent(Int.self, forKey: .currentVersion) ?? 0
        versions = try c.decodeIfPresent([GeneratedContentVersion].self, forKey: .versions) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    /// 跨端通用链接（artifact:// 网页链接解析与预览入口保留）
    public var canonicalURLString: String {
        ArtifactReference(id: id).canonicalURLString
    }

    /// HTTP 服务根路径（`/generated-content/<id>/`）
    public var httpPath: String {
        ArtifactReference(id: id).httpPath
    }

    /// 返回指定版本的元信息（nil 表示当前版本）
    public func versionInfo(_ version: Int? = nil) -> GeneratedContentVersion? {
        let target = version ?? currentVersion
        if let exact = versions.first(where: { $0.version == target }) {
            return exact
        }
        return version == nil ? versions.last : nil
    }

    /// 当前版本元信息
    public var currentVersionInfo: GeneratedContentVersion? {
        versionInfo(nil)
    }

    /// 当前版本入口文件的 HTTP 引用（网页走目录入口，媒体走具体版本文件）
    public func webReference(version: Int? = nil) -> ArtifactReference {
        ArtifactReference(id: id, version: version)
    }

    /// 指定版本入口文件的 HTTP 引用（如 `/generated-content/<id>/v1/content.png`）
    public func fileReference(version: Int? = nil) -> ArtifactReference? {
        let target = version ?? currentVersion
        guard let info = versionInfo(target), !info.entryFile.isEmpty else { return nil }
        return ArtifactReference(id: id, version: target, assetPath: info.entryFile)
    }
}

/// 生成内容卡片的时间副标题格式（今天 HH:mm / 昨天 HH:mm / 同年 MM-dd HH:mm / 跨年 yyyy-MM-dd）
public enum GeneratedContentTimeFormat {
    /// 今天与昨天的时间格式
    private static let clockFormat = "HH:mm"
    /// 同年非今昨的时间格式
    private static let monthDayFormat = "MM-dd HH:mm"
    /// 跨年的时间格式
    private static let yearFormat = "yyyy-MM-dd"

    public static func shortStamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return L("今天 ", "Today ") + format(date, pattern: clockFormat)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return L("昨天 ", "Yesterday ") + format(date, pattern: clockFormat)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return format(date, pattern: monthDayFormat)
        }
        return format(date, pattern: yearFormat)
    }

    private static func format(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = L10n.locale
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
