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

    @Test("ArtifactModel.showsServerName 仅在多服且未按单服筛选时为真")
    func artifactShowsServerNameExcludesSingleServerFilter() {
        let pool = ServerConnectionPool<ConversationModels>(clientKind: .app)
        pool.sync(addresses: ["127.0.0.1:17788", "127.0.0.1:17789"])
        defer { pool.stopAll() }

        let model = ArtifactModel(pool: pool)
        #expect(model.showsServerName)

        model.selectedServerId = pool.connections.first?.id
        #expect(!model.showsServerName)

        model.selectedServerId = nil
        #expect(model.showsServerName)
    }

    @Test("iOS 顶栏服务器状态随单服筛选联动，已归档项目仅多服未筛选时显示服务器名，项目空态含筛选分支")
    func iosBotListFilterLinkageAndEmptyStates() throws {
        let source = try Self.repoFile("Apps/iOS/LuluBotiOS/BotListView.swift")
        #expect(source.contains("private var displayedStatusConnection"))
        #expect(source.contains("showsServerName ? state.serverTitle(for: $0.connection.id) : nil"))
        let projectEmptyPart = source.components(separatedBy: "func projectEmptyOverlay()").dropFirst().joined()
        #expect(projectEmptyPart.contains("if activeServerFilterId != nil"))
    }

    @Test("iOS 搜索页补齐项目活跃时间、部分命中加载行与多服顶栏筛选按钮")
    func iosSearchRowDateLoadingAndServerFilter() throws {
        let searchSource = try Self.repoFile("Apps/iOS/LuluBotiOS/HomeSearchView.swift")
        #expect(searchSource.contains("date: row.latestActivity"))
        #expect(searchSource.contains("if isAwaitingResults && (!projects.isEmpty || !artifacts.isEmpty || !resultGroups.isEmpty)"))

        let navSource = try Self.repoFile("Apps/iOS/LuluBotiOS/ConversationNavigationHost.swift")
        #expect(navSource.contains("searchFilterBarItem"))
        #expect(navSource.contains("syncSearchFilterButton("))
    }

    @Test("Mac 侧栏空态检查快照加载与项目单服筛选，双端制品页补齐按类型筛空提示与 Mac 复制反馈")
    func emptyStatesAndArtifactCopyToastParity() throws {
        let macSidebar = try Self.repoFile("Sources/LuluBot/UI/SidebarLists.swift")
        #expect(macSidebar.contains("hasLoadedSnapshot"))
        let projectsCase = macSidebar.components(separatedBy: "case .projects:").dropFirst().joined()
        #expect(projectsCase.contains("state.activeServerFilterId != nil"))

        let macArtifacts = try Self.repoFile("Sources/LuluBot/UI/ArtifactsMacView.swift")
        #expect(macArtifacts.contains("model.selectedKind != .all"))
        #expect(macArtifacts.contains("已复制网页链接"))

        let iosArtifacts = try Self.repoFile("Apps/iOS/LuluBotiOS/ArtifactsView.swift")
        #expect(iosArtifacts.contains("model.selectedKind != .all"))
    }
}
