import Foundation

/// 单个版本快照的元信息
public struct ArtifactVersion: Codable, Equatable, Hashable, Sendable {
    public let version: Int
    public let createdAt: Date
    public let entryFile: String
    public let fileCount: Int
    public let totalBytes: Int

    public init(
        version: Int,
        createdAt: Date = Date(),
        entryFile: String = "index.html",
        fileCount: Int,
        totalBytes: Int
    ) {
        self.version = version
        self.createdAt = createdAt
        self.entryFile = entryFile
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }
}

/// 持久化在 `~/.lulubot/artifacts/<id>/meta.json` 的作品元数据
public struct ArtifactMeta: Codable, Equatable, Hashable, Sendable, Identifiable {
    public let id: String
    public var title: String
    public var description: String?
    public var botId: String?
    public var botName: String?
    public var currentVersion: Int
    public var versions: [ArtifactVersion]
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        title: String,
        description: String? = nil,
        botId: String? = nil,
        botName: String? = nil,
        currentVersion: Int,
        versions: [ArtifactVersion],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.description = description
        self.botId = botId
        self.botName = botName
        self.currentVersion = currentVersion
        self.versions = versions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// 跨端通用链接（Mac 与 iOS 均通过内置查看器打开）
    public var canonicalURLString: String {
        ArtifactReference(id: id).canonicalURLString
    }

    /// HTTP 服务根路径（`/a/<id>/`）
    public var httpPath: String {
        ArtifactReference(id: id).httpPath
    }
}

/// 指向某个 Artifact（可选指定版本号与子资源路径）的结构化引用，统一解析 `artifact://` 与 `/a/...`
public struct ArtifactReference: Equatable, Hashable, Sendable, Identifiable {
    /// 跨端自定义 URL Scheme
    public static let scheme = "artifact"
    /// 服务端 HTTP 挂载前缀
    public static let httpPrefix = "/a/"

    public let id: String
    public let version: Int?
    public let assetPath: String?

    public init(id: String, version: Int? = nil, assetPath: String? = nil) {
        self.id = id
        self.version = version
        self.assetPath = assetPath
    }

    /// 跨端通用链接（如 `artifact://compound-calc` 或 `artifact://compound-calc/v2`）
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

    /// 对应 `EngineServer` 的 HTTP 路径（如 `/a/compound-calc/` 或 `/a/compound-calc/v2/`）
    public var httpPath: String {
        var path = "\(Self.httpPrefix)\(id)/"
        if let version {
            path += "v\(version)/"
        }
        if let assetPath, !assetPath.isEmpty {
            path += assetPath
        }
        return path
    }

    /// 解析 `artifact://<id>[/v<N>][/<asset>]` 或 `http(s)://<host>/a/<id>[/v<N>][/<asset>]`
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
            guard path.hasPrefix(Self.httpPrefix) else { return nil }
            let rest = String(path.dropFirst(Self.httpPrefix.count))
            let components = rest
                .split(separator: "/", omittingEmptySubsequences: true)
                .map(String.init)
            guard let id = components.first, Self.isValidId(id) else { return nil }
            return parseTail(id: id, tail: Array(components.dropFirst()))
        }
        return nil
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

    /// 从回复 Markdown 中提取所有 `artifact://` 链接（优先保留 `[标题](artifact://...)` 标题，去重保序）
    public static func extractLinks(from markdown: String) -> [ArtifactLink] {
        guard markdown.contains("\(Self.scheme)://") else { return [] }
        var seen: Set<String> = []
        var links: [ArtifactLink] = []
        let ns = markdown as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        // 1. 先提取标准 Markdown 链接：[标题](artifact://id[/vN])
        if let mdRegex = try? NSRegularExpression(pattern: #"\[([^\[\]\n]+)\]\((artifact://[^\s)]+)\)"#) {
            for match in mdRegex.matches(in: markdown, range: fullRange) {
                let title = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawURL = ns.substring(with: match.range(at: 2))
                guard let url = URL(string: rawURL), let ref = parse(url) else { continue }
                let key = ref.canonicalURLString
                guard seen.insert(key).inserted else { continue }
                links.append(ArtifactLink(title: title.isEmpty ? ref.id : title, reference: ref))
            }
        }

        // 2. 再补齐裸露的 artifact://id[/vN] 链接
        if let bareRegex = try? NSRegularExpression(pattern: #"artifact://[a-z0-9][a-z0-9-]*(?:/v[0-9]+)?(?:/[^\s)\]`"'<>]+)?"#) {
            for match in bareRegex.matches(in: markdown, range: fullRange) {
                let rawURL = ns.substring(with: match.range)
                guard let url = URL(string: rawURL), let ref = parse(url) else { continue }
                let key = ref.canonicalURLString
                guard seen.insert(key).inserted else { continue }
                links.append(ArtifactLink(title: ref.id, reference: ref))
            }
        }

        return links
    }
}

/// 从 Bot 回复中提取出的 Artifact 卡片展示项（Mac 与 iOS 共用）
public struct ArtifactLink: Equatable, Hashable, Sendable, Identifiable {
    public let title: String
    public let reference: ArtifactReference

    public var id: String { reference.canonicalURLString }

    public init(title: String, reference: ArtifactReference) {
        self.title = title
        self.reference = reference
    }
}
