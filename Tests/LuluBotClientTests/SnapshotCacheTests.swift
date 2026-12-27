import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("本地缓存：冷启动先显示上次的数据，再按事件位置补发")
struct SnapshotCacheTests {
    private let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-cache-test-none.sock")

    private func makeCache() -> SnapshotCache {
        SnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
    }

    private func sampleMirror() -> EngineMirror {
        let mirror = EngineMirror()
        mirror.apply(.bots([Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")]))
        mirror.apply(.tasks([DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "hi", threadId: "a",  createdAt: Date(timeIntervalSince1970: 1))]))
        mirror.apply(.installedAgents(["codex"]))
        mirror.apply(.readCursors([:]))
        mirror.apply(.rexInstalled(true))
        mirror.apply(.botModels(["a": "gpt-5.4"]))
        mirror.apply(.speechRecognitionAvailable(true))
        return mirror
    }

    @Test("镜像导出的快照载入新镜像后内容一致")
    func mirrorSnapshotRoundTrips() {
        let restored = EngineMirror()
        for event in sampleMirror().snapshot().events { restored.apply(event) }
        #expect(restored.bots.map(\.id) == ["a"])
        #expect(restored.tasks(for: "a").map(\.id) == ["t1"])
        #expect(restored.botModels["a"] == "gpt-5.4")
    }

    @Test("按 server 地址分别存取，换了地址读不到")
    func cacheIsPerEndpoint() throws {
        let cache = makeCache()
        let cursor = EventCursor(epoch: "e", seq: 7)
        cache.save(SnapshotCache.Entry(snapshot: sampleMirror().snapshot(), cursor: cursor), for: endpoint)
        let loaded = try #require(cache.load(for: endpoint))
        #expect(loaded.cursor == cursor)
        #expect(loaded.snapshot.bots.map(\.id) == ["a"])
        #expect(cache.load(for: .unix(path: "/tmp/other.sock")) == nil)
    }

    @Test("有缓存时一开始连接就显示缓存内容，并从缓存的事件位置补发")
    func sessionRestoresCacheBeforeConnecting() {
        let cache = makeCache()
        let cursor = EventCursor(epoch: "e", seq: 7)
        var snapshot = sampleMirror().snapshot()
        snapshot.homeDirectory = "/Users/server"
        cache.save(SnapshotCache.Entry(snapshot: snapshot, cursor: cursor), for: endpoint)
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile), cache: cache)
        session.start()
        #expect(session.mirror.hasLoadedSnapshot)
        #expect(session.mirror.bots.map(\.id) == ["a"])
        #expect(session.mirror.botModels["a"] == "gpt-5.4")
        #expect(session.client.eventCursor == cursor)
        session.client.stop()
    }

    @Test("冷启动按缓存补发时也带回 server 主目录，回复里 ~ 开头的路径按 server 展开")
    func restoredCacheKeepsServerHomeDirectory() async throws {
        let cache = makeCache()
        var snapshot = sampleMirror().snapshot()
        snapshot.homeDirectory = "/Users/server"
        cache.save(SnapshotCache.Entry(snapshot: snapshot, cursor: EventCursor(epoch: "e", seq: 7)), for: endpoint)
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile), cache: cache)
        session.start()
        defer { session.client.stop() }
        #expect(session.remoteFiles.homeDirectory == "/Users/server")

        // 再存盘时主目录不能丢，否则下次冷启动又退回本机主目录
        session.saveCache()
        // 并行全量测试时主线程会先排队执行其他 UI 布局测试，等待上限留足余量
        let deadline = ContinuousClock.now + .seconds(10)
        while cache.load(for: endpoint)?.snapshot.homeDirectory == nil || cache.load(for: endpoint)?.snapshot.botModels == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(cache.load(for: endpoint)?.snapshot.homeDirectory == "/Users/server")
    }

    @Test("旧版缓存没有 schemaVersion 时不走补发，连上后拉一次全量快照补齐新增字段")
    func legacyCacheWithoutSchemaVersionPullsFullSnapshot() {
        let cache = makeCache()
        let snapshot = sampleMirror().snapshot()
        cache.save(
            SnapshotCache.Entry(snapshot: snapshot, cursor: EventCursor(epoch: "e", seq: 7), schemaVersion: 0),
            for: endpoint
        )
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile), cache: cache)
        session.start()
        defer { session.client.stop() }
        #expect(session.mirror.bots.map(\.id) == ["a"])
        #expect(session.client.eventCursor == nil)
    }

    @Test("旧缓存没有 server 主目录时不走补发，连上后拉一次全量快照补齐")
    func cacheWithoutHomeDirectoryPullsFullSnapshot() {
        let cache = makeCache()
        cache.save(SnapshotCache.Entry(snapshot: sampleMirror().snapshot(), cursor: EventCursor(epoch: "e", seq: 7)), for: endpoint)
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile), cache: cache)
        session.start()
        defer { session.client.stop() }
        #expect(session.mirror.bots.map(\.id) == ["a"])
        #expect(session.client.eventCursor == nil)
    }
}
