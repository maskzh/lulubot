import Foundation

/// 本地版本化 Artifacts 存储（`~/.lulubot/artifacts/<id>/meta.json` + `v<N>/`），零 Apple 专属框架依赖，支持 Linux
public struct ArtifactStore: Sendable {
    public enum StoreError: LocalizedError {
        case invalidId(String)
        case invalidPath(String)
        case missingEntryFile
        case notFound(String)
        case versionNotFound(String, Int)
        case limitExceeded(String)

        public var errorDescription: String? {
            switch self {
            case .invalidId(let id):
                return "Artifact ID 不合法（仅支持小写字母、数字和连字符，长度 1–64）：\(id)"
            case .invalidPath(let path):
                return "Artifact 资源路径不合法：\(path)"
            case .missingEntryFile:
                return "发布 Artifact 必须包含入口页面 index.html（通过 html、files 或 source_dir 提供）"
            case .notFound(let id):
                return "找不到 Artifact：\(id)"
            case .versionNotFound(let id, let version):
                return "Artifact「\(id)」不存在版本 v\(version)"
            case .limitExceeded(let message):
                return message
            }
        }
    }

    /// 默认入口 HTML 文件名
    public static let entryFileName = "index.html"
    /// 元数据文件名
    public static let metaFileName = "meta.json"
    /// Artifact ID 最大长度
    public static let maxIdLength = 64
    /// 单次发布允许的最大总字节数（20 MB）
    public static let maxPublishBytes = 20 * 1024 * 1024
    /// 单次发布允许的最大文件数
    public static let maxFileCount = 200
    /// `artifact_read` 单次默认返回的最大文本字节数（64 KB）
    public static let maxReadTextBytes = 64 * 1024

    public let artifactsDirURL: URL

    public init(rootURL: URL) {
        self.artifactsDirURL = rootURL.appendingPathComponent("artifacts", isDirectory: true)
    }

    public init(store: BotStore = BotStore()) {
        self.init(rootURL: store.rootURL)
    }

    // MARK: - 校验与路径辅助

    /// 校验 Artifact ID：只允许小写字母、数字与连字符，必须以字母或数字开头
    public static func isValidId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= maxIdLength else { return false }
        guard let first = id.first, first.isASCII, first.isLetter && first.isLowercase || first.isNumber else {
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

    /// 根据标题生成安全的默认 ID（带短随机后缀避免冲突）
    public static func generateId(from title: String) -> String {
        let base = title.luluBotSlug(fallback: "artifact")
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        let combined = "\(base)-\(suffix)"
        return String(combined.prefix(maxIdLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    /// 按文件扩展名映射标准 Content-Type
    public static func mimeType(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "txt": return "text/plain; charset=utf-8"
        case "md": return "text/markdown; charset=utf-8"
        case "wasm": return "application/wasm"
        default: return "application/octet-stream"
        }
    }

    private func artifactDir(for id: String) -> URL {
        artifactsDirURL.appendingPathComponent(id, isDirectory: true)
    }

    private func metaURL(for id: String) -> URL {
        artifactDir(for: id).appendingPathComponent(Self.metaFileName)
    }

    private func versionDir(for id: String, version: Int) -> URL {
        artifactDir(for: id).appendingPathComponent("v\(version)", isDirectory: true)
    }

    // MARK: - 发布 / 读取 / 列表 / 删除

    /// 发布新 Artifact 或为已有 Artifact 发布下一个版本（v1 → v2 → …）
    @discardableResult
    public func publish(
        id rawId: String? = nil,
        title: String,
        description: String? = nil,
        botId: String? = nil,
        botName: String? = nil,
        html: String? = nil,
        files: [String: String]? = nil,
        sourceDir: String? = nil
    ) throws -> ArtifactMeta {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = trimmedTitle.isEmpty ? "Untitled Artifact" : trimmedTitle

        let id: String
        if let rawId, !rawId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let normalized = rawId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.isValidId(normalized) else { throw StoreError.invalidId(rawId) }
            id = normalized
        } else {
            id = Self.generateId(from: resolvedTitle)
        }

        // 收集本次版本的所有文件载荷（相对路径 -> Data）
        var payload: [String: Data] = [:]

        if let sourceDir, !sourceDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (sourceDir as NSString).expandingTildeInPath
            let srcURL = URL(fileURLWithPath: expanded).resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: srcURL.path, isDirectory: &isDir), isDir.boolValue else {
                throw StoreError.invalidPath(sourceDir)
            }
            try collectFiles(from: srcURL, into: &payload)
        }

        if let files {
            for (relPath, content) in files {
                guard Self.isSafeRelativePath(relPath) else { throw StoreError.invalidPath(relPath) }
                payload[relPath] = Data(content.utf8)
            }
        }

        if let html {
            payload[Self.entryFileName] = Data(html.utf8)
        }

        guard payload[Self.entryFileName] != nil else {
            throw StoreError.missingEntryFile
        }
        guard payload.count <= Self.maxFileCount else {
            throw StoreError.limitExceeded("文件数量超过上限（最多 \(Self.maxFileCount) 个）")
        }
        let totalBytes = payload.values.reduce(0) { $0 + $1.count }
        guard totalBytes <= Self.maxPublishBytes else {
            throw StoreError.limitExceeded("总体积超过上限（最大 \(Self.maxPublishBytes / 1024 / 1024) MB）")
        }

        let existing = try? loadMeta(id: id)
        let nextVersion = (existing?.currentVersion ?? 0) + 1
        let targetDir = versionDir(for: id, version: nextVersion)
        let fm = FileManager.default
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        for (relPath, data) in payload {
            let fileURL = targetDir.appendingPathComponent(relPath)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
        }

        let now = Date()
        let versionInfo = ArtifactVersion(
            version: nextVersion,
            createdAt: now,
            entryFile: Self.entryFileName,
            fileCount: payload.count,
            totalBytes: totalBytes
        )
        let meta = ArtifactMeta(
            id: id,
            title: resolvedTitle,
            description: description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? existing?.description,
            botId: botId ?? existing?.botId,
            botName: botName ?? existing?.botName,
            currentVersion: nextVersion,
            versions: (existing?.versions ?? []) + [versionInfo],
            createdAt: existing?.createdAt ?? now,
            updatedAt: now
        )
        try saveMeta(meta)
        return meta
    }

    public func loadMeta(id: String) throws -> ArtifactMeta {
        guard Self.isValidId(id) else { throw StoreError.invalidId(id) }
        let url = metaURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw StoreError.notFound(id)
        }
        let data = try Data(contentsOf: url)
        return try Self.decoder.decode(ArtifactMeta.self, from: data)
    }

    public func list(botId: String? = nil) -> [ArtifactMeta] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: artifactsDirURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var items: [ArtifactMeta] = []
        for dir in entries {
            let id = dir.lastPathComponent
            guard Self.isValidId(id), let meta = try? loadMeta(id: id) else { continue }
            if let botId, meta.botId != botId { continue }
            items.append(meta)
        }
        return items.sorted { $0.updatedAt > $1.updatedAt }
    }

    public func listFiles(id: String, version: Int? = nil) throws -> [String] {
        let meta = try loadMeta(id: id)
        let resolvedVersion = version ?? meta.currentVersion
        let dir = versionDir(for: id, version: resolvedVersion)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw StoreError.versionNotFound(id, resolvedVersion)
        }
        let resolvedRoot = dir.resolvingSymlinksInPath().path
        let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        guard let enumerator = FileManager.default.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var paths: [String] = []
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            let real = fileURL.resolvingSymlinksInPath().path
            if real.hasPrefix(prefix) {
                paths.append(String(real.dropFirst(prefix.count)))
            }
        }
        return paths.sorted()
    }

    /// 定位待响应的静态文件及其 Content-Type（供 HTTP 沙箱服务直接读取）
    public func resolveFile(
        id: String,
        version: Int? = nil,
        relativePath: String? = nil
    ) throws -> (url: URL, mimeType: String) {
        let meta = try loadMeta(id: id)
        let resolvedVersion = version ?? meta.currentVersion
        let dir = versionDir(for: id, version: resolvedVersion)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw StoreError.versionNotFound(id, resolvedVersion)
        }
        let targetRel = (relativePath?.isEmpty == false ? relativePath! : Self.entryFileName)
        guard Self.isSafeRelativePath(targetRel) else {
            throw StoreError.invalidPath(targetRel)
        }
        let candidate = dir.appendingPathComponent(targetRel)
        let realRoot = dir.resolvingSymlinksInPath().path
        let rootPrefix = realRoot.hasSuffix("/") ? realRoot : realRoot + "/"
        let realTarget = candidate.resolvingSymlinksInPath().path
        guard realTarget.hasPrefix(rootPrefix) else {
            throw StoreError.invalidPath(targetRel)
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: realTarget, isDirectory: &isDir), !isDir.boolValue else {
            throw StoreError.notFound("\(id)/v\(resolvedVersion)/\(targetRel)")
        }
        return (URL(fileURLWithPath: realTarget), Self.mimeType(for: targetRel))
    }

    /// 读取指定文件文本内容（供 `artifact_read` 给 Agent 检查与迭代使用）
    public func readFileText(
        id: String,
        version: Int? = nil,
        relativePath: String = entryFileName,
        maxBytes: Int = maxReadTextBytes
    ) throws -> (text: String, truncated: Bool) {
        let (url, _) = try resolveFile(id: id, version: version, relativePath: relativePath)
        let data = try Data(contentsOf: url)
        let truncated = data.count > maxBytes
        let slice = truncated ? data.prefix(maxBytes) : data[...]
        return (String(decoding: slice, as: UTF8.self), truncated)
    }

    public func delete(id: String) throws {
        guard Self.isValidId(id) else { throw StoreError.invalidId(id) }
        let dir = artifactDir(for: id)
        guard FileManager.default.fileExists(atPath: dir.path) else {
            throw StoreError.notFound(id)
        }
        try FileManager.default.removeItem(at: dir)
    }

    // MARK: - 内部持久化与目录收集

    private func collectFiles(from root: URL, into payload: inout [String: Data]) throws {
        let rootPath = root.resolvingSymlinksInPath().path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        var runningBytes = payload.values.reduce(0) { $0 + $1.count }
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if values?.isSymbolicLink == true { continue }
            guard values?.isRegularFile == true else { continue }
            let real = fileURL.resolvingSymlinksInPath().path
            guard real.hasPrefix(prefix) else { continue }
            let rel = String(real.dropFirst(prefix.count))
            guard Self.isSafeRelativePath(rel) else { continue }
            guard payload.count < Self.maxFileCount else {
                throw StoreError.limitExceeded("文件数量超过上限（最多 \(Self.maxFileCount) 个）")
            }
            let size = values?.fileSize ?? 0
            guard runningBytes + size <= Self.maxPublishBytes else {
                throw StoreError.limitExceeded("总体积超过上限（最大 \(Self.maxPublishBytes / 1024 / 1024) MB）")
            }
            let data = try Data(contentsOf: fileURL)
            runningBytes += data.count
            payload[rel] = data
        }
    }

    private func saveMeta(_ meta: ArtifactMeta) throws {
        let dir = artifactDir(for: meta.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try Self.encoder.encode(meta)
        try data.write(to: metaURL(for: meta.id), options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
