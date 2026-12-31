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

    @Test("ClientPreferences 缺失排序字段时缺省解码为默认排序，写入后完整往返")
    func clientPreferencesBackwardCompatAndRoundTrip() throws {
        let legacyJSON = #"{"language":"en","chatFontSize":"medium"}"#
        let decodedLegacy = try JSONDecoder().decode(ClientPreferences.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.projectSortOrder == .recentActivity)
        #expect(decodedLegacy.artifactSortOrder == .recentUpdated)

        var prefs = ClientPreferences()
        prefs.projectSortOrder = .name
        prefs.artifactSortOrder = .createdAt
        let encoded = try JSONEncoder().encode(prefs)
        let roundTripped = try JSONDecoder().decode(ClientPreferences.self, from: encoded)
        #expect(roundTripped.projectSortOrder == .name)
        #expect(roundTripped.artifactSortOrder == .createdAt)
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

    @MainActor
    @Test("ArtifactModel 跨服支持按最近更新、创建时间与名称排序")
    func artifactModelSorting() throws {
        let pool = ServerConnectionPool<ConversationModels>(clientKind: .app)
        defer { pool.stopAll() }
        let s1 = try #require(pool.add(address: "127.0.0.1:201"))
        let s2 = try #require(pool.add(address: "127.0.0.1:202"))

        func meta(_ id: String, title: String, created: TimeInterval, updated: TimeInterval) -> ArtifactMeta {
            ArtifactMeta(
                id: id,
                kind: ArtifactKind.web,
                title: title,
                currentVersion: 1,
                versions: [ArtifactVersion(version: 1, fileCount: 1, totalBytes: 10)],
                createdAt: Date(timeIntervalSince1970: created),
                updatedAt: Date(timeIntervalSince1970: updated)
            )
        }

        s1.session.mirror.apply(.artifacts([
            meta("a1", title: "作品 10", created: 100, updated: 500),
            meta("a2", title: "Alpha", created: 300, updated: 300),
        ]))
        s2.session.mirror.apply(.artifacts([
            meta("a3", title: "作品 2", created: 200, updated: 400),
        ]))

        let model = ArtifactModel(pool: pool)
        // 默认按最近更新倒序
        #expect(model.visibleEntries.map(\.meta.id) == ["a1", "a3", "a2"])

        // 按创建时间倒序
        model.sortOrder = .createdAt
        #expect(model.visibleEntries.map(\.meta.id) == ["a2", "a3", "a1"])

        // 按名称自然序升序（作品 2 在作品 10 前）
        model.sortOrder = .name
        let byName = model.visibleEntries.map(\.meta.id)
        #expect(byName.firstIndex(of: "a3")! < byName.firstIndex(of: "a1")!)
    }

    @MainActor
    @Test("ProjectMoreMenu 与 ArtifactMoreMenu 单服不展示服务器分组、多服附带服务器分组")
    func sharedMoreMenusStructure() {
        let singleServer = [ServerFilterMenuItem(id: "local", title: "本机", symbolName: "laptopcomputer")]
        let multiServers = [
            ServerFilterMenuItem(id: "local", title: "本机", symbolName: "laptopcomputer"),
            ServerFilterMenuItem(id: "remote", title: "云端", symbolName: "server.rack"),
        ]

        let projectSingle = ProjectMoreMenu.model(selectedSort: .recentActivity, onSelectSort: { _ in }, servers: singleServer)
        #expect(projectSingle.elements.count == 1)
        let projectMulti = ProjectMoreMenu.model(selectedSort: .name, onSelectSort: { _ in }, servers: multiServers, selectedServerId: "remote")
        #expect(projectMulti.elements.count == 2)

        let artifactSingle = ArtifactMoreMenu.model(
            selectedSort: .recentUpdated, onSelectSort: { _ in },
            selectedKind: .all, countForKind: { _ in 0 }, onSelectKind: { _ in },
            servers: singleServer
        )
        #expect(artifactSingle.elements.count == 2)
        let artifactMulti = ArtifactMoreMenu.model(
            selectedSort: .createdAt, onSelectSort: { _ in },
            selectedKind: .web, countForKind: { _ in 1 }, onSelectKind: { _ in },
            servers: multiServers, selectedServerId: "local"
        )
        #expect(artifactMulti.elements.count == 3)
    }

    @MainActor
    @Test("ArtifactMoreMenu 类型筛选分组排在排序方式之前")
    func artifactMoreMenuPutsTypeFirst() {
        let menu = ArtifactMoreMenu.model(
            selectedSort: .recentUpdated, onSelectSort: { _ in },
            selectedKind: .all, countForKind: { _ in 0 }, onSelectKind: { _ in }
        )
        let titles = menu.elements.compactMap { element -> String? in
            if case .group(let title, _) = element.content { return title }
            return nil
        }
        #expect(titles == [L("类型", "Type"), L("排序方式", "Sort By")])
    }
}
