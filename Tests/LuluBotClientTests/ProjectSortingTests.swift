import Foundation
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Testing
@testable import LuluBotClient

@Suite("项目列表排序")
struct ProjectSortingTests {
    private struct Item: Equatable {
        let id: String
        let name: String
        let createdAt: Date
        let lastActiveAt: Date?
    }

    private func makeItem(_ id: String, name: String, created: TimeInterval, active: TimeInterval?) -> Item {
        Item(
            id: id,
            name: name,
            createdAt: Date(timeIntervalSince1970: created),
            lastActiveAt: active.map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func sort(_ items: [Item], order: ProjectSortOrder) -> [String] {
        ProjectSorting.sort(items, order: order) { item in
            ProjectSorting.SortKey(
                id: item.id,
                name: item.name,
                createdAt: item.createdAt,
                lastActiveAt: item.lastActiveAt
            )
        }.map(\.id)
    }

    @Test("三种排序方式：最近活跃、创建时间、名称自然序与平局兜底")
    func allSortOrders() {
        let items = [
            makeItem("s1|p1", name: "项目 10", created: 100, active: 300),
            makeItem("s1|p2", name: "项目 2", created: 400, active: nil),
            makeItem("s1|p3", name: "Alpha", created: 200, active: 500),
            makeItem("s2|p4", name: "beta", created: 300, active: nil),
        ]

        // 最近活跃：有活跃时间在前倒序，无活跃时间按创建时间倒序沉底
        #expect(sort(items, order: .recentActivity) == ["s1|p3", "s1|p1", "s1|p2", "s2|p4"])

        // 创建时间：最新在前
        #expect(sort(items, order: .createdAt) == ["s1|p2", "s2|p4", "s1|p3", "s1|p1"])

        // 名称：自然序升序（项目 2 排在项目 10 前，Alpha 排在 beta 前）
        let byName = sort(items, order: .name)
        let idxP2 = byName.firstIndex(of: "s1|p2")!
        let idxP10 = byName.firstIndex(of: "s1|p1")!
        let idxAlpha = byName.firstIndex(of: "s1|p3")!
        let idxBeta = byName.firstIndex(of: "s2|p4")!
        #expect(idxP2 < idxP10)
        #expect(idxAlpha < idxBeta)
    }

    @Test("ClientPreferences 缺失 projectSortOrder 时缺省解码为最近活跃，写入后完整往返")
    func clientPreferencesBackwardCompatAndRoundTrip() throws {
        let legacyJSON = #"{"language":"en","chatFontSize":"medium"}"#
        let decodedLegacy = try JSONDecoder().decode(ClientPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.projectSortOrder == .recentActivity)

        var prefs = ClientPreferences()
        prefs.projectSortOrder = .name
        let encoded = try JSONEncoder().encode(prefs)
        let roundTripped = try JSONDecoder().decode(ClientPreferences.self, from: encoded)
        #expect(roundTripped.projectSortOrder == .name)
    }

    @MainActor
    @Test("ServerConnectionPool.sortedActiveProjectItems 跨服支持三种排序")
    func poolSortedActiveProjectItems() throws {
        let pool = ServerConnectionPool<ConversationModels>(clientKind: .app)
        defer { pool.stopAll() }
        let s1 = try #require(pool.add(address: "127.0.0.1:101"))
        let s2 = try #require(pool.add(address: "127.0.0.1:102"))

        func setup(
            _ conn: ServerConnection<ConversationModels>,
            projects: [(id: String, name: String, created: TimeInterval)],
            threads: [(id: String, projectId: String, active: TimeInterval)]
        ) {
            let mirror = conn.session.mirror
            let lead = Bot(id: "lead-\(conn.id)", name: "负责人", agentId: "codex", workspacePath: "/tmp/l", isLead: true)
            mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
            mirror.apply(.bots([lead]))
            mirror.apply(.projects(projects.map {
                Project(id: $0.id, name: $0.name, leadBotId: lead.id, createdAt: Date(timeIntervalSince1970: $0.created))
            }))
            mirror.apply(.threads(ThreadDelta(
                upserted: threads.map {
                    BotThread(id: $0.id, botId: lead.id, projectId: $0.projectId, title: $0.id, kind: .user, lastActiveAt: Date(timeIntervalSince1970: $0.active))
                },
                removedIds: []
            )))
        }

        setup(s1, projects: [("p1", "Beta", 10), ("p3", "Delta", 30)], threads: [("t1", "p1", 100)])
        setup(s2, projects: [("p2", "Alpha", 20)], threads: [("t2", "p2", 300)])

        #expect(pool.sortedActiveProjectItems(order: .recentActivity).map(\.project.id) == ["p2", "p1", "p3"])
        #expect(pool.sortedActiveProjectItems(order: .createdAt).map(\.project.id) == ["p3", "p2", "p1"])
        #expect(pool.sortedActiveProjectItems(order: .name).map(\.project.id) == ["p2", "p1", "p3"])

        // HomeFilterState 联合筛选与排序：未筛选返回跨服排序结果，选定单服只保留该服且保持排序
        let filter = HomeFilterState()
        #expect(filter.activeProjectItems(in: pool, order: .name).map(\.project.id) == ["p2", "p1", "p3"])
        filter.selectedServerId = s1.id
        #expect(filter.activeProjectItems(in: pool, order: .createdAt).map(\.project.id) == ["p3", "p1"])
        #expect(filter.activeProjectItems(in: pool, order: .recentActivity).map(\.project.id) == ["p1", "p3"])
    }
}
