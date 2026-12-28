import Foundation
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit
import Testing

@MainActor
private final class HomeFilterMockModels: ServerConversationModels {
    let mirror: EngineMirror
    let remoteFiles: RemoteFiles
    var earlierHistoryLoader: (@MainActor (String, String?, Int) async -> TaskHistoryPage?)?

    required init(mirror: EngineMirror, remoteFiles: RemoteFiles, chatFontSize: ChatFontSize, showsReplyActions: Bool) {
        self.mirror = mirror
        self.remoteFiles = remoteFiles
    }

    func apply(_ event: EngineEvent) {}
    func invalidateRendering(chatFontSize: ChatFontSize) {}
}

@MainActor
@Suite("首页共享服务器筛选状态")
struct HomeFilterStateTests {
    private func makePool() -> ServerConnectionPool<HomeFilterMockModels> {
        let pool = ServerConnectionPool<HomeFilterMockModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        pool.sync(addresses: ["127.0.0.1:1", "127.0.0.1:2"])
        return pool
    }

    @Test("未筛选时返回全部连接，筛选有效服务器后只保留该服务器")
    func activeAndFilteredConnections() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connections = pool.connections
        #expect(connections.count == 2)
        let first = try #require(connections.first)
        let filter = HomeFilterState()

        #expect(filter.activeServerId(in: connections) == nil)
        #expect(filter.isActive(in: connections) == false)
        #expect(filter.filteredConnections(from: connections).map(\.id) == connections.map(\.id))

        filter.selectedServerId = first.id
        #expect(filter.activeServerId(in: connections) == first.id)
        #expect(filter.isActive(in: connections))
        #expect(filter.filteredConnections(from: connections).map(\.id) == [first.id])
    }

    @Test("所选服务器不在连接中时回退为全部")
    func invalidSelectionFallsBackToAll() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connections = pool.connections
        let filter = HomeFilterState(selectedServerId: "missing.local:7788")

        #expect(filter.activeServerId(in: connections) == nil)
        #expect(filter.isActive(in: connections) == false)
        #expect(filter.filteredConnections(from: connections).map(\.id) == connections.map(\.id))
    }

    @Test("连接列表变化时清理失效筛选，仍存在则保留")
    func reconcileCleansStaleSelection() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connections = pool.connections
        let first = try #require(connections.first)
        let filter = HomeFilterState(selectedServerId: first.id)

        filter.reconcile(with: connections)
        #expect(filter.selectedServerId == first.id)

        let remaining = connections.filter { $0.id != first.id }
        filter.reconcile(with: remaining)
        #expect(filter.selectedServerId == nil)
    }
}
