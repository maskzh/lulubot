import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Testing

@MainActor
@Suite("首页多服筛选、搜索与空态双端对齐回归")
struct HomeFilterSearchParityTests {
    private static func repoFile(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    @Test("HomeFilterState.focusedConnection 与 ArtifactModel.showsServerName 在多服/单服筛选下行为一致")
    func filterFocusedConnectionAndArtifactServerName() {
        let pool = ServerConnectionPool<ConversationModels>(clientKind: .app)
        pool.sync(addresses: ["127.0.0.1:17788", "127.0.0.1:17789"])
        defer { pool.stopAll() }

        let filter = HomeFilterState()
        #expect(filter.focusedConnection(in: pool.connections) == nil)
        let first = pool.connections[0]
        filter.selectedServerId = first.id
        #expect(filter.focusedConnection(in: pool.connections)?.id == first.id)

        let model = ArtifactModel(pool: pool)
        #expect(model.showsServerName)
        model.selectedServerId = first.id
        #expect(!model.showsServerName)
        model.selectedServerId = nil
        #expect(model.showsServerName)

        // 单服时未筛选也直接聚焦到唯一连接
        pool.sync(addresses: ["127.0.0.1:17788"])
        filter.selectedServerId = nil
        #expect(filter.focusedConnection(in: pool.connections)?.id == pool.connections.first?.id)
    }

    @Test("ListMoreMenu.serverFilterMenu 统一构造「全部 + 各服务器」勾选与回调")
    func sharedServerFilterMenuBuildsAndSelects() {
        var picked: String? = "unset"
        let menu = ListMoreMenu.serverFilterMenu(
            servers: [
                ServerFilterMenuItem(id: "s1", title: "Alpha", symbolName: "laptopcomputer"),
                ServerFilterMenuItem(id: "s2", title: "Beta", symbolName: "server.rack"),
            ],
            selectedServerId: "s2",
            onSelectServer: { picked = $0 }
        )
        let actions = menu.elements.compactMap { element -> MenuAction? in
            if case .action(let action) = element.content { return action }
            return nil
        }
        #expect(actions.map(\.title) == [L("全部", "All"), "Alpha", "Beta"])
        #expect(actions.map(\.isChecked) == [false, false, true])
        actions[1].handler()
        #expect(picked == "s1")
        actions[0].handler()
        #expect(picked == nil)
    }

    @Test("两端复用共享筛选菜单、聚焦连接与制品空态/菜单，并补齐搜索时间与加载行")
    func sharedWiringAcrossMacAndIOS() throws {
        let botList = try Self.repoFile("Apps/iOS/LuluBotiOS/BotListView.swift")
        #expect(botList.contains("filter.focusedConnection(in: connections)"))
        #expect(botList.contains("ListMoreMenu.serverFilterMenu("))
        #expect(botList.contains("showsServerName ? state.serverTitle(for: $0.connection.id) : nil"))
        #expect(botList.components(separatedBy: "func projectEmptyOverlay()").dropFirst().joined().contains("if activeServerFilterId != nil"))

        let searchSource = try Self.repoFile("Apps/iOS/LuluBotiOS/HomeSearchView.swift")
        #expect(searchSource.contains("date: row.latestActivity"))
        #expect(searchSource.contains("if isAwaitingResults && (!projects.isEmpty || !artifacts.isEmpty || !resultGroups.isEmpty)"))

        let navSource = try Self.repoFile("Apps/iOS/LuluBotiOS/ConversationNavigationHost.swift")
        #expect(navSource.contains("searchFilterBarItem"))
        #expect(navSource.contains("ListMoreMenu.serverFilterMenu("))

        let macSidebarChrome = try Self.repoFile("Sources/LuluBot/UI/SidebarChrome.swift")
        #expect(macSidebarChrome.contains("state.homeFilter.focusedConnection(in: connections)"))
        #expect(macSidebarChrome.contains("ListMoreMenu.serverFilterMenu("))

        let macSidebarLists = try Self.repoFile("Sources/LuluBot/UI/SidebarLists.swift")
        #expect(macSidebarLists.contains("hasLoadedSnapshot"))
        #expect(macSidebarLists.components(separatedBy: "case .projects:").dropFirst().joined().contains("state.activeServerFilterId != nil"))

        let macArtifacts = try Self.repoFile("Sources/LuluBot/UI/ArtifactsMacView.swift")
        #expect(macArtifacts.contains("ArtifactEmptyStateView("))
        #expect(macArtifacts.contains("ArtifactCardMenu.model("))

        let iosArtifacts = try Self.repoFile("Apps/iOS/LuluBotiOS/ArtifactsView.swift")
        #expect(iosArtifacts.contains("ArtifactEmptyStateView("))
        #expect(iosArtifacts.contains("ArtifactCardMenu.model("))
    }
}
