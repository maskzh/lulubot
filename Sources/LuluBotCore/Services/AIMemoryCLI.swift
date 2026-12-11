import Foundation

/// 用内置 ai-memory 命令行读写记忆库：每次调用起一个短命进程（约 10 毫秒），平时不常驻任何记忆进程
public struct AIMemoryCLI: MemoryBackend {
    /// 新记忆的级别：长期保存（不指定时为 mid，7 天后过期）
    static let saveTier = "long"
    /// 单次调用的超时（秒）
    static let timeout: TimeInterval = 10

    let executable: String
    let database: URL
    /// 独立 HOME：不读取用户自己的 ai-memory 配置
    let home: URL

    public init(executable: String, database: URL, home: URL) {
        self.executable = executable
        self.database = database
        self.home = home
    }

    public func list(namespace: String?, limit: Int) async throws -> [MemoryRecord] {
        var args = ["list", "--limit", String(limit)]
        if let namespace { args += ["--namespace=\(namespace)"] }
        let json = try await run(args)
        return (json["memories"] as? [[String: Any]] ?? []).compactMap(Self.record)
    }

    public func get(id: String) async throws -> MemoryRecord? {
        guard Self.isValidId(id) else { return nil }
        // 不存在时命令行报错退出，视为找不到
        guard let json = try? await run(["get", id]) else { return nil }
        return (json["memory"] as? [String: Any]).flatMap(Self.record)
    }

    public func save(namespace: String, title: String, content: String, tags: [String], agentId: String) async throws -> MemoryRecord {
        // 一律用 --key=value：内容以「-」开头时不会被当成选项
        var args = ["store", "--namespace=\(namespace)", "--title=\(title)", "--content=\(content)", "--tier=\(Self.saveTier)", "--agent-id=\(agentId)"]
        if !tags.isEmpty { args.append("--tags=\(tags.joined(separator: ","))") }
        guard let record = Self.record(try await run(args)) else { throw MemoryError("记忆保存失败") }
        return record
    }

    public func update(id: String, title: String?, content: String?, tags: [String]?) async throws -> MemoryRecord {
        guard Self.isValidId(id) else { throw MemoryError("找不到记忆 \(id)") }
        var args = ["update", id]
        if let title { args.append("--title=\(title)") }
        if let content { args.append("--content=\(content)") }
        if let tags { args.append("--tags=\(tags.joined(separator: ","))") }
        guard let record = Self.record(try await run(args)) else { throw MemoryError("记忆更新失败") }
        return record
    }

    public func delete(id: String) async throws {
        guard Self.isValidId(id) else { throw MemoryError("找不到记忆 \(id)") }
        _ = try await run(["delete", id])
    }

    private func run(_ args: [String]) async throws -> [String: Any] {
        let output = try await ProcessRunner.runAsync(
            executable: executable,
            arguments: args + ["--db=\(database.path)", "--json"],
            timeout: Self.timeout,
            extraEnvironment: ["HOME": home.path]
        )
        return (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any] ?? [:]
    }

    /// 记忆 id 是 UUID：只放行字母数字与连字符，避免被当成选项
    static func isValidId(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("-") && id.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
    }

    static func record(_ json: [String: Any]) -> MemoryRecord? {
        guard let id = json["id"] as? String, let namespace = json["namespace"] as? String else { return nil }
        return MemoryRecord(
            id: id,
            namespace: namespace,
            title: json["title"] as? String ?? "",
            content: json["content"] as? String ?? "",
            tags: json["tags"] as? [String] ?? [],
            updatedAt: json["updated_at"] as? String ?? json["created_at"] as? String ?? ""
        )
    }
}
