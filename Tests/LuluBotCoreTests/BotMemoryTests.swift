import Foundation
import Testing
@testable import LuluBotCore

/// 内存实现的记忆后端
private actor FakeMemoryBackend: MemoryBackend {
    var records: [MemoryRecord]
    private var nextId = 0

    init(_ records: [MemoryRecord]) { self.records = records }

    func list(namespace: String?, limit: Int) -> [MemoryRecord] {
        Array(records.filter { namespace == nil || $0.namespace == namespace }.prefix(limit))
    }

    func get(id: String) -> MemoryRecord? { records.first { $0.id == id } }

    func save(namespace: String, title: String, content: String, tags: [String], agentId: String) -> MemoryRecord {
        nextId += 1
        let record = MemoryRecord(id: "new-\(nextId)", namespace: namespace, title: title, content: content, tags: tags)
        records.append(record)
        return record
    }

    func update(id: String, title: String?, content: String?, tags: [String]?) -> MemoryRecord {
        let index = records.firstIndex { $0.id == id }!
        if let title { records[index].title = title }
        if let content { records[index].content = content }
        if let tags { records[index].tags = tags }
        return records[index]
    }

    func delete(id: String) { records.removeAll { $0.id == id } }
}

@Suite("Bot 记忆：普通 Bot 只管自己的、读共享的；共享与其他 Bot 的只有 Lead 能写")
struct BotMemoryTests {
    private let worker = Bot(name: "Worker", agentId: "claude-code", workspacePath: "/tmp/w")
    private var lead: Bot {
        var bot = Bot(name: "Lead", agentId: "claude-code", workspacePath: "/tmp/l")
        bot.isLead = true
        return bot
    }

    private func backend() -> FakeMemoryBackend {
        FakeMemoryBackend([
            MemoryRecord(id: "w1", namespace: worker.memoryNamespace, title: "用户偏好", content: "喜欢简洁回复", updatedAt: "2026-12-01"),
            MemoryRecord(id: "w2", namespace: worker.memoryNamespace, title: "项目", content: "仓库在 lulubot", updatedAt: "2026-12-02"),
            MemoryRecord(id: "s1", namespace: MemoryBootHook.sharedNamespace, title: "通用约定", content: "回复用简体中文", updatedAt: "2026-12-03"),
            MemoryRecord(id: "o1", namespace: "bot-other", title: "别人的", content: "简洁的秘密", updatedAt: "2026-12-04")
        ])
    }

    @Test("中文关键词按子串匹配，命中词多的在前；普通 Bot 只搜自己的与共享的")
    func searchesOwnAndShared() async throws {
        let memory = BotMemory(backend: backend(), caller: worker)
        #expect(try await memory.search(query: "简洁").map(\.id) == ["w1"])
        #expect(try await memory.search(query: "回复 简洁").map(\.id) == ["w1", "s1"])
        await #expect(throws: MemoryError.self) { try await memory.search(query: "简洁", namespace: "bot-other") }
        await #expect(throws: MemoryError.self) { try await memory.search(query: "简洁", namespace: BotMemory.allNamespaces) }
    }

    @Test("普通 Bot：增删改只限自己的，写共享记忆被拒并提示告诉 lead")
    func workerWritesOnlyOwn() async throws {
        let store = backend()
        let memory = BotMemory(backend: store, caller: worker)
        let saved = try await memory.save(title: "新事实", content: "x")
        #expect(saved.namespace == worker.memoryNamespace)
        _ = try await memory.update(id: "w1", title: nil, content: "喜欢非常简洁", tags: nil)
        try await memory.delete(id: "w2")
        #expect(await store.get(id: "w2") == nil)

        let sharedError = await #expect(throws: MemoryError.self) {
            try await memory.save(title: "通用", content: "y", namespace: MemoryBootHook.sharedNamespace)
        }
        #expect(sharedError?.message.contains("lead") == true)
        await #expect(throws: MemoryError.self) { try await memory.update(id: "s1", title: "改", content: nil, tags: nil) }
        await #expect(throws: MemoryError.self) { try await memory.delete(id: "o1") }
        #expect(try await memory.list(namespace: MemoryBootHook.sharedNamespace).map(\.id) == ["s1"])
        await #expect(throws: MemoryError.self) { try await memory.list(namespace: "bot-other") }
    }

    @Test("Lead：能写共享记忆、整理其他 Bot 的记忆，并能搜索与列出全部")
    func leadManagesAll() async throws {
        let store = backend()
        let memory = BotMemory(backend: store, caller: lead)
        #expect(try await memory.save(title: "通用", content: "y", namespace: MemoryBootHook.sharedNamespace).namespace == MemoryBootHook.sharedNamespace)
        try await memory.delete(id: "o1")
        #expect(try await memory.search(query: "简洁", namespace: BotMemory.allNamespaces).map(\.id) == ["w1"])
        #expect(try await memory.list(namespace: BotMemory.allNamespaces).count == 4)
    }

    @Test("ai-memory 命令行往返：长期保存、按 namespace 列出、更新、删除（本机装了 ai-memory 才跑）")
    func cliRoundTrip() async throws {
        let executable = "/Applications/LuluBot.app/Contents/Helpers/ai-memory"
        guard FileManager.default.isExecutableFile(atPath: executable) else { return }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-memory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cli = AIMemoryCLI(executable: executable, database: root.appendingPathComponent("m.db"), home: root)

        let saved = try await cli.save(namespace: "bot-x", title: "-以横杠开头", content: "-内容", tags: ["a", "b"], agentId: "bot-x")
        #expect(saved.title == "-以横杠开头" && saved.content == "-内容" && saved.tags == ["a", "b"])
        #expect(try await cli.list(namespace: "bot-x", limit: 10).map(\.id) == [saved.id])
        #expect(try await cli.list(namespace: "bot-y", limit: 10).isEmpty)
        #expect(try await cli.update(id: saved.id, title: nil, content: "改过", tags: nil).content == "改过")
        #expect(try await cli.get(id: saved.id)?.namespace == "bot-x")
        try await cli.delete(id: saved.id)
        #expect(try await cli.get(id: saved.id) == nil)
        #expect(try await cli.get(id: "--help") == nil)
    }
}
