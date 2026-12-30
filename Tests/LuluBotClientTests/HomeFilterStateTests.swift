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

    @Test("按当前服务器筛选分别汇总对话与活跃项目未读数")
    func filteredUnreadCountsFollowSelectedServer() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connections = pool.connections
        let first = try #require(connections.first)
        let second = try #require(connections.last)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        func makeTask(id: String, botId: String, threadId: String, offset: TimeInterval) -> DispatchTask {
            let at = baseDate.addingTimeInterval(offset)
            return DispatchTask(
                id: id,
                botId: botId,
                botName: botId,
                prompt: "q",
                threadId: threadId,
                createdAt: at,
                completedAt: at,
                status: .completed,
                reply: TaskReply(text: "a", createdAt: at)
            )
        }

        // 服务器 1：2 条对话未读 + 1 条活跃项目未读 + 1 条归档项目消息（不计入）
        let m1 = first.session.mirror
        m1.apply(.bots([Bot(id: "b1", name: "Bot1", agentId: "codex", workspacePath: "/tmp/b1")]))
        m1.apply(.projects([
            Project(id: "p1", name: "P1", dir: "/tmp/p1", leadBotId: "b1", status: .active, createdAt: baseDate),
            Project(id: "p1-arch", name: "P1A", dir: "/tmp/p1a", leadBotId: "b1", status: .archived, createdAt: baseDate)
        ]))
        m1.apply(.threads(ThreadDelta(upserted: [
            BotThread(id: "b1", botId: "b1", title: "主会话", kind: .default, status: .open),
            BotThread(id: "t-p1", botId: "b1", projectId: "p1", title: "项目1", kind: .user, status: .open),
            BotThread(id: "t-p1-arch", botId: "b1", projectId: "p1-arch", title: "归档", kind: .user, status: .open)
        ], removedIds: [])))
        m1.apply(.readCursors(["b1": baseDate, "t-p1": baseDate, "t-p1-arch": baseDate]))
        m1.apply(.tasks([
            makeTask(id: "s1-c1", botId: "b1", threadId: "b1", offset: 1),
            makeTask(id: "s1-c2", botId: "b1", threadId: "b1", offset: 2),
            makeTask(id: "s1-p1", botId: "b1", threadId: "t-p1", offset: 3),
            makeTask(id: "s1-pa", botId: "b1", threadId: "t-p1-arch", offset: 4)
        ]))

        // 服务器 2：1 条对话未读 + 3 条活跃项目未读
        let m2 = second.session.mirror
        m2.apply(.bots([Bot(id: "b2", name: "Bot2", agentId: "codex", workspacePath: "/tmp/b2")]))
        m2.apply(.projects([
            Project(id: "p2", name: "P2", dir: "/tmp/p2", leadBotId: "b2", status: .active, createdAt: baseDate)
        ]))
        m2.apply(.threads(ThreadDelta(upserted: [
            BotThread(id: "b2", botId: "b2", title: "主会话", kind: .default, status: .open),
            BotThread(id: "t-p2", botId: "b2", projectId: "p2", title: "项目2", kind: .user, status: .open)
        ], removedIds: [])))
        m2.apply(.readCursors(["b2": baseDate, "t-p2": baseDate]))
        m2.apply(.tasks([
            makeTask(id: "s2-c1", botId: "b2", threadId: "b2", offset: 1),
            makeTask(id: "s2-p1", botId: "b2", threadId: "t-p2", offset: 2),
            makeTask(id: "s2-p2", botId: "b2", threadId: "t-p2", offset: 3),
            makeTask(id: "s2-p3", botId: "b2", threadId: "t-p2", offset: 4)
        ]))

        let filter = HomeFilterState()
        // 未筛选：汇总两台服务器
        #expect(filter.chatUnreadCount(in: connections) == 3)
        #expect(filter.projectUnreadCount(in: connections) == 4)

        // 筛选服务器 1
        filter.selectedServerId = first.id
        #expect(filter.chatUnreadCount(in: connections) == 2)
        #expect(filter.projectUnreadCount(in: connections) == 1)

        // 筛选服务器 2
        filter.selectedServerId = second.id
        #expect(filter.chatUnreadCount(in: connections) == 1)
        #expect(filter.projectUnreadCount(in: connections) == 3)

        // 失效筛选回退全部
        filter.selectedServerId = "missing.local:7788"
        #expect(filter.chatUnreadCount(in: connections) == 3)
        #expect(filter.projectUnreadCount(in: connections) == 4)
    }
}
