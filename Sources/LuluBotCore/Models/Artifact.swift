import Foundation

/// 制品（Artifact）类型常量：kind 按开放字符串处理，新增类型只需约定新的标识即可复用统一模型与页面。
public enum ArtifactKind {
    /// 网页（沙箱托管的可交互网页）
    public static let web = "web"
    /// 图片
    public static let image = "image"
    /// 视频
    public static let video = "video"
}

/// 制品来源信息（生成工具、完整提示词与可选模型）
public struct ArtifactSource: Codable, Equatable, Hashable, Sendable {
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

/// 单个版本快照的元信息（所有制品类型通用的基础字段 + 媒体可选信息）
public struct ArtifactVersion: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let createdAt: Date
    public let entryFile: String
    public let fileCount: Int
    public let totalBytes: Int
    public let mimeType: String?
    public let width: Int?
    public let height: Int?
    public let durationMs: Int?
    /// 服务端是否已保存该版本的网页封面快照
    public let hasCover: Bool

    private enum CodingKeys: String, CodingKey {
        case version, createdAt, entryFile, fileCount, totalBytes, mimeType, width, height, durationMs, hasCover
    }

    public init(
        version: Int,
        createdAt: Date = Date(),
        entryFile: String = "index.html",
        fileCount: Int,
        totalBytes: Int,
        mimeType: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        durationMs: Int? = nil,
        hasCover: Bool = false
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
        self.hasCover = hasCover
    }

    /// 兼容旧版服务端与旧 `meta.json`：缺少 hasCover 时按 false 处理
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        entryFile = try c.decode(String.self, forKey: .entryFile)
        fileCount = try c.decode(Int.self, forKey: .fileCount)
        totalBytes = try c.decode(Int.self, forKey: .totalBytes)
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType)
        width = try c.decodeIfPresent(Int.self, forKey: .width)
        height = try c.decodeIfPresent(Int.self, forKey: .height)
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        hasCover = try c.decodeIfPresent(Bool.self, forKey: .hasCover) ?? false
    }
}

/// 持久化在 `<LULUBOT_HOME>/artifacts/<id>/meta.json` 的统一制品元数据
public struct ArtifactMeta: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public var kind: String
    public var title: String
    public var description: String?
    public var botId: String?
    public var botName: String?
    public var source: ArtifactSource?
    public var currentVersion: Int
    public var versions: [ArtifactVersion]
    public let createdAt: Date
    public var updatedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, kind, title, description, botId, botName, source, currentVersion, versions, createdAt, updatedAt
    }

    public init(
        id: String,
        kind: String = ArtifactKind.web,
        title: String,
        description: String? = nil,
        botId: String? = nil,
        botName: String? = nil,
        source: ArtifactSource? = nil,
        currentVersion: Int,
        versions: [ArtifactVersion],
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

    /// 解码元数据：kind 必填，未知 kind 原样保留
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        kind = try c.decode(String.self, forKey: .kind)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        description = try c.decodeIfPresent(String.self, forKey: .description)
        botId = try c.decodeIfPresent(String.self, forKey: .botId)
        botName = try c.decodeIfPresent(String.self, forKey: .botName)
        source = try c.decodeIfPresent(ArtifactSource.self, forKey: .source)
        currentVersion = try c.decodeIfPresent(Int.self, forKey: .currentVersion) ?? 0
        versions = try c.decodeIfPresent([ArtifactVersion].self, forKey: .versions) ?? []
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }

    /// 跨端通用链接（artifact://）
    public var canonicalURLString: String {
        ArtifactReference(id: id).canonicalURLString
    }

    /// HTTP 服务根路径（`/artifacts/<id>/`）
    public var httpPath: String {
        ArtifactReference(id: id).httpPath
    }

    /// 返回指定版本的元信息（nil 表示当前版本）
    public func versionInfo(_ version: Int? = nil) -> ArtifactVersion? {
        let target = version ?? currentVersion
        if let exact = versions.first(where: { $0.version == target }) {
            return exact
        }
        return version == nil ? versions.last : nil
    }

    /// 当前版本元信息
    public var currentVersionInfo: ArtifactVersion? {
        versionInfo(nil)
    }

    /// 指定版本入口页面的跨端引用（网页走目录入口）
    public func webReference(version: Int? = nil) -> ArtifactReference {
        ArtifactReference(id: id, version: version)
    }

    /// 指定版本入口文件的 HTTP 引用（如 `/artifacts/<id>/v1/content.png`）
    public func fileReference(version: Int? = nil) -> ArtifactReference? {
        let target = version ?? currentVersion
        guard let info = versionInfo(target), !info.entryFile.isEmpty else { return nil }
        return ArtifactReference(id: id, version: target, assetPath: info.entryFile)
    }

    /// 指定版本网页封面的 HTTP 引用（`/artifacts/<id>/.covers/v<N>.jpg`）
    public func coverReference(version: Int? = nil) -> ArtifactReference {
        let target = version ?? currentVersion
        return ArtifactReference(id: id, assetPath: ArtifactReference.coverAssetPath(version: target))
    }
}

/// 制品卡片的时间与时长格式（今天 HH:mm / 昨天 / 7 天内星期几 / 同年 M/d / 跨年 yyyy/M/d）
public enum ArtifactTimeFormat {
    /// 今天的时间格式
    private static let clockFormat = "HH:mm"
    /// 7 天内的星期格式
    private static let weekdayFormat = "EEE"
    /// 同年非近 7 天的日期格式
    private static let monthDayFormat = "M/d"
    /// 跨年的日期格式
    private static let yearFormat = "yyyy/M/d"
    /// 显示星期的天数窗口（含昨天之前、不含 7 天前）
    private static let weekdayWindowDays = 7

    public static func shortStamp(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return format(date, pattern: clockFormat)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return L("昨天", "Yesterday")
        }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days > 0, days < weekdayWindowDays {
            return format(date, pattern: weekdayFormat)
        }
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return format(date, pattern: monthDayFormat)
        }
        return format(date, pattern: yearFormat)
    }

    /// 将视频时长毫秒数格式化为 "m:ss" 或 "h:mm:ss"
    public static func durationText(_ durationMs: Int) -> String {
        let totalSeconds = max(0, durationMs / 1000)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    private static func format(_ date: Date, pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = L10n.locale
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

/// 指向某个制品（可选指定版本号与子资源路径）的结构化引用，统一解析 `artifact://` 与 `/artifacts/...`
public struct ArtifactReference: Equatable, Hashable, Sendable, Identifiable {
    /// 跨端自定义 URL Scheme
    public static let scheme = "artifact"
    /// 服务端制品 HTTP 统一挂载前缀
    public static let artifactHTTPPrefix = "/artifacts/"
    /// 网页封面所在只读子目录名
    public static let coverDirectory = ".covers"

    /// 指定版本封面的相对资源路径（`.covers/v<N>.jpg`，与本地缓存路径映射共用）
    public static func coverAssetPath(version: Int) -> String {
        "\(coverDirectory)/v\(version).jpg"
    }

    public let id: String
    public let version: Int?
    public let assetPath: String?

    public var canonicalURLString: String {
        var result = "\(Self.scheme)://\(id)"
        if let version {
            result += "/v\(version)"
        }
        if let assetPath, !assetPath.isEmpty {
            result += "/\(assetPath)"
        }
        return result
    }

    public var identifier: String { canonicalURLString }

    public init(id: String, version: Int? = nil, assetPath: String? = nil) {
        self.id = id
        self.version = version
        self.assetPath = assetPath
    }

    /// 对应 `EngineServer` 的 HTTP 路径（如 `/artifacts/compound-calc/` 或 `/artifacts/compound-calc/v2/`）
    public var httpPath: String {
        var path = "\(Self.artifactHTTPPrefix)\(id)/"
        if let version {
            path += "v\(version)/"
        }
        if let assetPath, !assetPath.isEmpty {
            path += assetPath
        }
        return path
    }

    /// 解析 `artifact://<id>[/v<N>][/<asset>]` 或 `http(s)://<host>/artifacts/<id>[/v<N>][/<asset>]`
    public static func parse(_ url: URL) -> ArtifactReference? {
        let lowerScheme = url.scheme?.lowercased()
        if lowerScheme == Self.scheme {
            guard let host = url.host, Self.isValidId(host) else { return nil }
            let components = url.path
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            return parseTail(id: host, tail: components)
        }
        if lowerScheme == "http" || lowerScheme == "https" {
            let path = url.path
            guard path.hasPrefix(Self.artifactHTTPPrefix) else {
                return nil
            }
            let rest = String(path.dropFirst(Self.artifactHTTPPrefix.count))
            let components = rest
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard let id = components.first, Self.isValidId(id) else { return nil }
            return parseTail(id: id, tail: Array(components.dropFirst()))
        }
        return nil
    }

    /// Markdown 图片尺寸字典键：artifact:// 图片使用 canonicalURLString，避免 url.path 为空互相撞 key；其余使用 url.path
    public static func pixelSizeKey(for url: URL) -> String {
        parse(url)?.canonicalURLString ?? url.path
    }

    private static func parseTail(id: String, tail: [String]) -> ArtifactReference? {
        var remaining = tail
        var version: Int?
        if let first = remaining.first,
           first.hasPrefix("v"),
           first.count > 1,
           let parsedVersion = Int(first.dropFirst()),
           parsedVersion > 0 {
            version = parsedVersion
            remaining.removeFirst()
        }
        if remaining.isEmpty {
            return ArtifactReference(id: id, version: version, assetPath: nil)
        }
        let asset = remaining.joined(separator: "/")
        guard Self.isSafeRelativePath(asset) else { return nil }
        return ArtifactReference(id: id, version: version, assetPath: asset)
    }

    /// Artifact ID 最大长度
    public static let maxIdLength = 64

    /// 校验 Artifact ID：只允许小写字母、数字与连字符，必须以字母或数字开头
    public static func isValidId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxIdLength else { return false }
        guard let first = id.first, first.isASCII, (first.isLetter && first.isLowercase) || first.isNumber else {
            return false
        }
        return id.allSatisfy { ch in
            ch.isASCII && ((ch.isLetter && ch.isLowercase) || ch.isNumber || ch == "-")
        }
    }

    /// 校验相对资源路径：禁止绝对路径、空段、`.` / `..` 穿越与反斜杠
    public static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else {
            return false
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        return segments.allSatisfy { segment in
            !segment.isEmpty && segment != "." && segment != ".."
        }
    }

    /// 从文本中提取所有引用的制品 ID（去重保序），供按镜像元数据补齐尺寸与类型
    public static func extractIDs(from text: String) -> [String] {
        guard text.contains("\(Self.scheme)://") else { return [] }
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        guard let regex = try? NSRegularExpression(pattern: #"artifact://([a-z0-9][a-z0-9-]*)"#) else { return [] }
        var seen: Set<String> = []
        var ids: [String] = []
        for match in regex.matches(in: text, range: fullRange) {
            let id = ns.substring(with: match.range(at: 1))
            guard Self.isValidId(id), seen.insert(id).inserted else { continue }
            ids.append(id)
        }
        return ids
    }

    /// 从回复 Markdown 中提取所有 `artifact://` 链接（优先保留 `[标题](artifact://...)` 标题，去重保序）；
    /// 排除图片语法 `![alt](artifact://id)`，避免同一张图既内联又重复生成卡片
    public static func extractLinks(from markdown: String) -> [ArtifactLink] {
        guard markdown.contains("\(Self.scheme)://") else { return [] }
        let ns = markdown as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        let imageRanges = imageSyntaxRanges(in: markdown, fullRange: fullRange)
        func overlapsImage(_ range: NSRange) -> Bool {
            imageRanges.contains { NSIntersectionRange($0, range).length > 0 }
        }

        var seen: Set<String> = []
        var links: [ArtifactLink] = []

        // 1. 先提取标准 Markdown 链接：[标题](artifact://id[/vN])
        if let mdRegex = try? NSRegularExpression(pattern: #"(?<!!)\[([^\[\]\n]+)\]\((artifact://[^\s)]+)\)"#) {
            for match in mdRegex.matches(in: markdown, range: fullRange) {
                guard !overlapsImage(match.range) else { continue }
                let title = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawURL = ns.substring(with: match.range(at: 2))
                guard let url = URL(string: rawURL), let ref = parse(url) else { continue }
                let key = ref.canonicalURLString
                guard seen.insert(key).inserted else { continue }
                links.append(ArtifactLink(title: title.isEmpty ? ref.id : title, reference: ref))
            }
        }

        // 2. 再补齐裸露的 artifact://id[/vN] 链接（跳过图片语法内部）
        if let bareRegex = try? NSRegularExpression(pattern: #"artifact://[a-z0-9][a-z0-9-]*(?:/v[0-9]+)?(?:/[^\s)\]`"'<>]+)?"#) {
            for match in bareRegex.matches(in: markdown, range: fullRange) {
                guard !overlapsImage(match.range) else { continue }
                let rawURL = ns.substring(with: match.range)
                guard let url = URL(string: rawURL), let ref = parse(url) else { continue }
                let key = ref.canonicalURLString
                guard seen.insert(key).inserted else { continue }
                links.append(ArtifactLink(title: ref.id, reference: ref))
            }
        }

        return links
    }

    /// 匹配 `![alt](artifact://...)` 图片语法的原文范围
    private static func imageSyntaxRanges(in markdown: String, fullRange: NSRange) -> [NSRange] {
        // 支持 Markdown 图片可选标题：`![alt](artifact://id "title")` / `'title'` / `(title)`
        guard let regex = try? NSRegularExpression(pattern: #"!\[[^\]\n]*\]\(\s*artifact://[^\s)]+(?:\s+(?:"[^"\n]*"|'[^'\n]*'|\([^)\n]*\)))?\s*\)"#) else { return [] }
        return regex.matches(in: markdown, range: fullRange).map(\.range)
    }
}

/// 从 Bot 回复中提取出的制品卡片展示项（Mac 与 iOS 共用）
public struct ArtifactLink: Equatable, Hashable, Sendable, Identifiable {
    public let title: String
    public let reference: ArtifactReference
    /// 制品类型（web / image / video / 扩展类型）；nil 表示元数据缺失
    public let kind: String?
    /// 制品当前版本（用于卡片显示版本号）
    public let currentVersion: Int?
    /// 视频时长毫秒（来自版本元数据）
    public let durationMs: Int?

    public var id: String { reference.canonicalURLString }

    public init(
        title: String,
        reference: ArtifactReference,
        kind: String? = nil,
        currentVersion: Int? = nil,
        durationMs: Int? = nil
    ) {
        self.title = title
        self.reference = reference
        self.kind = kind
        self.currentVersion = currentVersion
        self.durationMs = durationMs
    }
}
