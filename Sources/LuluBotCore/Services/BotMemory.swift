import Foundation

/// 一条记忆
public struct MemoryRecord: Sendable, Equatable {
    public var id: String
    public var namespace: String
    public var title: String
    public var content: String
    public var tags: [String]
    /// 最近更新时间（ISO 8601 文本，用于同分时排序）
    public var updatedAt: String

    public init(id: String, namespace: String, title: String, content: String, tags: [String] = [], updatedAt: String = "") {
        self.id = id
        self.namespace = namespace
        self.title = title
        self.content = content
        self.tags = tags
        self.updatedAt = updatedAt
    }
}

/// 记忆的存储后端（生产用 ai-memory 命令行，测试用内存实现）
public protocol MemoryBackend: Sendable {
    /// namespace 为 nil 时列出全部
    func list(namespace: String?, limit: Int) async throws -> [MemoryRecord]
    func get(id: String) async throws -> MemoryRecord?
    func save(namespace: String, title: String, content: String, tags: [String], agentId: String) async throws -> MemoryRecord
    func update(id: String, title: String?, content: String?, tags: [String]?) async throws -> MemoryRecord
    func delete(id: String) async throws
}

/// Bot 的记忆：普通 Bot 只能增删改自己的记忆、可以读共享记忆；Lead 能读写所有 namespace（共享记忆只有 Lead 写）
public struct BotMemory: Sendable {
    /// 搜索时每个 namespace 最多扫描的条数（每个 Bot 的记忆通常只有几十条）
    static let scanLimit = 1000
    /// 默认返回条数
    public static let defaultLimit = 20
    /// 表示「所有 namespace」的参数值（仅 Lead）
    public static let allNamespaces = "all"

    let backend: any MemoryBackend
    let caller: Bot

    public init(backend: any MemoryBackend, caller: Bot) {
        self.backend = backend
        self.caller = caller
    }

    private var own: String { caller.memoryNamespace }
    private var shared: String { MemoryBootHook.sharedNamespace }

    /// 按关键词搜索：普通 Bot 查自己的与共享的；Lead 可指定 namespace 或 all。
    /// ai-memory 的关键词检索不切分中文，这里列出后按子串匹配打分
    public func search(query: String, namespace: String? = nil, limit: Int = defaultLimit) async throws -> [MemoryRecord] {
        let terms = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { throw MemoryError("缺少搜索词") }
        var records: [MemoryRecord] = []
        for scope in try readScopes(namespace) {
            records += try await backend.list(namespace: scope, limit: Self.scanLimit)
        }
        let scored = records.compactMap { record -> (MemoryRecord, Int)? in
            let haystack = ([record.title, record.content] + record.tags).joined(separator: "\n").lowercased()
            let score = terms.filter { haystack.contains($0) }.count
            return score > 0 ? (record, score) : nil
        }
        return scored
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.updatedAt > $1.0.updatedAt }
            .prefix(limit)
            .map(\.0)
    }

    /// 列出记忆（整理用）：默认列自己的；普通 Bot 还能列共享的，Lead 可列任意 namespace 或 all
    public func list(namespace: String? = nil, limit: Int = defaultLimit) async throws -> [MemoryRecord] {
        let scope = namespace ?? own
        if scope == Self.allNamespaces {
            guard caller.isLead else { throw MemoryError("只有 lead 能查看所有 Bot 的记忆") }
            return try await backend.list(namespace: nil, limit: limit)
        }
        try checkReadable(scope)
        return try await backend.list(namespace: scope, limit: limit)
    }

    /// 写一条记忆：默认写自己的；只有 Lead 能写共享或其他 Bot 的
    public func save(title: String, content: String, tags: [String] = [], namespace: String? = nil) async throws -> MemoryRecord {
        let scope = namespace ?? own
        try checkWritable(scope)
        return try await backend.save(namespace: scope, title: title, content: content, tags: tags, agentId: own)
    }

    public func update(id: String, title: String?, content: String?, tags: [String]?) async throws -> MemoryRecord {
        try checkWritable(try await existing(id).namespace)
        return try await backend.update(id: id, title: title, content: content, tags: tags)
    }

    public func delete(id: String) async throws {
        try checkWritable(try await existing(id).namespace)
        try await backend.delete(id: id)
    }

    private func existing(_ id: String) async throws -> MemoryRecord {
        guard let record = try await backend.get(id: id) else { throw MemoryError("找不到记忆 \(id)") }
        return record
    }

    /// 搜索范围：nil 为 [自己, 共享]，all 为全部（仅 Lead）
    private func readScopes(_ namespace: String?) throws -> [String?] {
        guard let namespace else { return [own, shared] }
        if namespace == Self.allNamespaces {
            guard caller.isLead else { throw MemoryError("只有 lead 能搜索所有 Bot 的记忆") }
            return [nil]
        }
        try checkReadable(namespace)
        return [namespace]
    }

    private func checkReadable(_ namespace: String) throws {
        guard caller.isLead || namespace == own || namespace == shared else {
            throw MemoryError("只能查看自己（\(own)）与共享（\(shared)）的记忆")
        }
    }

    private func checkWritable(_ namespace: String) throws {
        guard caller.isLead || namespace == own else {
            throw MemoryError(namespace == shared
                ? "共享记忆只有 lead 能写：通用的事实请告诉 lead，由它整理进共享记忆"
                : "只能修改自己（\(own)）的记忆")
        }
    }

    /// 给 Agent 看的列表文本
    public static func format(_ records: [MemoryRecord]) -> String {
        guard !records.isEmpty else { return "没有找到记忆" }
        return records.map { record in
            let tags = record.tags.isEmpty ? "" : "，标签 \(record.tags.joined(separator: "、"))"
            return "- [\(record.id)] \(record.title)（\(record.namespace)\(tags)）\n  \(record.content)"
        }.joined(separator: "\n")
    }
}

/// 记忆操作失败（权限不足、找不到等），原文返回给 Agent
public struct MemoryError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
