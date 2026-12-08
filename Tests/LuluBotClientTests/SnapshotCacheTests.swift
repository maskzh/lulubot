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
        mirror.apply(.tasks([DispatchTask(id: "t1", botId: "a", botName: "A", prompt: "hi", groupId: nil, inboxDirPath: "/tmp/t1", createdAt: Date(timeIntervalSince1970: 1))]))
        mirror.apply(.railOrder(["a"]))
        mirror.apply(.installedAgents(["codex"]))
        mirror.apply(.readCursors([:]))
        mirror.apply(.rexInstalled(true))
        mirror.apply(.botModels(["a": "gpt-5.4"]))
        return mirror
    }

    @Test("镜像导出的快照载入新镜像后内容一致")
    func mirrorSnapshotRoundTrips() {
        let restored = EngineMirror()
        for event in sampleMirror().snapshot().events { restored.apply(event) }
        #expect(restored.bots.map(\.id) == ["a"])
        #expect(restored.tasks(for: "a").map(\.id) == ["t1"])
        #expect(restored.railOrder == ["a"])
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
        cache.save(SnapshotCache.Entry(snapshot: sampleMirror().snapshot(), cursor: cursor), for: endpoint)
        let session = EngineSession(client: EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile), cache: cache)
        session.start()
        #expect(session.mirror.hasLoadedSnapshot)
        #expect(session.mirror.bots.map(\.id) == ["a"])
        #expect(session.mirror.botModels["a"] == "gpt-5.4")
        #expect(session.client.eventCursor == cursor)
        session.client.stop()
    }
}
