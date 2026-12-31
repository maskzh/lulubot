import Foundation
@testable import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Testing

@MainActor
@Suite("全局搜索聚合模型")
struct HomeSearchModelTests {
    private func makePool() -> ServerConnectionPool<ConversationModels> {
        let pool = ServerConnectionPool<ConversationModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        pool.sync(addresses: ["alpha-host:7788", "beta-host:7788"])
        return pool
    }

    private func artifact(
        id: String,
        title: String,
        kind: String = ArtifactKind.web,
        description: String? = nil,
        botName: String? = nil,
        updatedAt: TimeInterval
    ) -> ArtifactMeta {
        ArtifactMeta(
            id: id,
            kind: kind,
            title: title,
            description: description,
            botName: botName,
            currentVersion: 1,
            versions: [ArtifactVersion(version: 1, fileCount: 1, totalBytes: 10)],
            updatedAt: Date(timeIntervalSince1970: updatedAt)
        )
    }

    private func hit(_ conversationId: String, at seconds: TimeInterval) -> SearchMessageHit {
        SearchMessageHit(
            taskId: "t-\(conversationId)",
            role: "user",
            kind: "prompt",
            text: "内容 \(conversationId)",
            createdAt: Date(timeIntervalSince1970: seconds)
        )
    }

    private func page(_ groups: [(id: String, seconds: TimeInterval)]) -> SearchMessagesPage {
        let conversations = groups.map { item in
            SearchConversationGroup(
                conversationId: item.id,
                name: item.id,
                totalHits: 1,
                hits: [hit(item.id, at: item.seconds)]
            )
        }
        return SearchMessagesPage(conversations: conversations, totalHits: conversations.count, hasMore: false)
    }

    @Test("活跃项目与制品按字段匹配并受服务器筛选约束，空查询不返回结果")
    func projectsAndArtifactsMatching() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let first = try #require(pool.connections.first)
        let second = try #require(pool.connections.last)
        #expect(first.id != second.id)

        first.session.mirror.apply(.bots([Bot(id: "lead-a", name: "Lead A", agentId: "codex", workspacePath: "/tmp/a", isLead: true)]))
        first.session.mirror.apply(.projects([
            Project(id: "p-a", name: "Alpha 项目", leadBotId: "lead-a", createdAt: Date(timeIntervalSince1970: 1)),
            Project(id: "p-b", name: "Beta", leadBotId: "lead-a", createdAt: Date(timeIntervalSince1970: 2)),
        ]))
        first.session.mirror.apply(.artifacts([
            artifact(id: "art-1", title: "猫网页", description: "可爱小猫", botName: "Lulu", updatedAt: 200),
        ]))

        second.session.mirror.apply(.bots([Bot(id: "lead-b", name: "Lead B", agentId: "codex", workspacePath: "/tmp/b", isLead: true)]))
        second.session.mirror.apply(.projects([
            Project(id: "p-r", name: "Alpha 远程", leadBotId: "lead-b", createdAt: Date(timeIntervalSince1970: 3)),
        ]))
        second.session.mirror.apply(.artifacts([
            artifact(id: "art-2", title: "季度报告", description: "季度总结", botName: "BetaBot", updatedAt: 300),
        ]))

        let filter = HomeFilterState()
        let model = HomeSearchModel(pool: pool, filter: filter)

        #expect(!model.isSearchActive)
        #expect(model.matchedProjects.isEmpty)
        #expect(model.matchedArtifacts.isEmpty)

        model.query = "alpha"
        #expect(model.matchedProjects.map(\.project.id).sorted() == ["p-a", "p-r"])
        // 多服汇总时服务器名同样参与制品匹配
        #expect(model.matchedArtifacts.map(\.meta.id) == ["art-1"])

        model.query = "可爱"
        #expect(model.matchedArtifacts.map(\.meta.id) == ["art-1"])

        model.query = "betabot"
        #expect(model.matchedArtifacts.map(\.meta.id) == ["art-2"])

        model.query = "alpha-host"
        #expect(model.matchedArtifacts.map(\.meta.id) == ["art-1"])

        filter.selectedServerId = second.id
        #expect(model.activeServerId == second.id)
        model.query = "alpha"
        #expect(model.matchedProjects.map(\.project.id) == ["p-r"])
        model.query = "可爱"
        #expect(model.matchedArtifacts.isEmpty)
        model.query = "beta-host"
        #expect(model.matchedArtifacts.map(\.meta.id) == ["art-2"])
    }

    @Test("对话消息复用搜索状态机并只搜索筛选后的服务器")
    func messageSearchAggregation() async throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let first = try #require(pool.connections.first)
        let second = try #require(pool.connections.last)
        let botA = Bot(id: "bot-a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let botB = Bot(id: "bot-b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        first.session.mirror.apply(.bots([botA]))
        first.session.mirror.apply(.threads(ThreadDelta(
            upserted: [BotThread(id: "bot-a", botId: "bot-a", title: "A", kind: .default)],
            removedIds: []
        )))
        second.session.mirror.apply(.bots([botB]))
        second.session.mirror.apply(.threads(ThreadDelta(
            upserted: [BotThread(id: "bot-b", botId: "bot-b", title: "B", kind: .default)],
            removedIds: []
        )))

        var searchedIds: [String] = []
        let messageSearch = ConversationSearchModel<ConversationModels>(
            debounce: .zero,
            search: { connection, _ in
                searchedIds.append(connection.id)
                if connection.id == first.id { return self.page([("bot-a", seconds: 100)]) }
                return self.page([("bot-b", seconds: 200)])
            },
            isConnected: { _ in true }
        )
        let filter = HomeFilterState(selectedServerId: second.id)
        let model = HomeSearchModel(pool: pool, filter: filter, messageSearch: messageSearch, initialQuery: "  hello  ")
        #expect(model.trimmedQuery == "hello")
        #expect(model.isSearchActive)
        await model.update()

        #expect(searchedIds == [second.id])
        #expect(model.messageGroups.map(\.ref.conversationId) == ["bot-b"])
        #expect(!model.isAwaitingMessageResults)
        #expect(!model.isEmpty)

        model.query = "next"
        #expect(model.messageGroups.isEmpty)
        #expect(model.isAwaitingMessageResults)
    }

    @Test("对话页与项目页的消息搜索各自独立请求：对话页只含私聊，项目页只含项目会话")
    func splitsMessageGroupsByProject() async throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let first = try #require(pool.connections.first)
        let lead = Bot(id: "lead", name: "Lead", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
        first.session.mirror.apply(.bots([lead]))
        first.session.mirror.apply(.projects([Project(id: "prj-1", name: "项目", leadBotId: "lead", status: .active)]))
        first.session.mirror.apply(.threads(ThreadDelta(
            upserted: [
                BotThread(id: "lead", botId: "lead", title: "Lead", kind: .default),
                BotThread(id: "t-lead", botId: "lead", projectId: "prj-1", title: "项目话题", kind: .user),
            ],
            removedIds: []
        )))
        let messageSearch = ConversationSearchModel<ConversationModels>(
            debounce: .zero,
            search: { _, _ in self.page([("lead", seconds: 200)]) },
            isConnected: { _ in true }
        )
        let projectMessageSearch = ConversationSearchModel<ConversationModels>(
            debounce: .zero,
            search: { _, _ in self.page([("t-lead", seconds: 100)]) },
            isConnected: { _ in true }
        )
        let filter = HomeFilterState(selectedServerId: first.id)
        let model = HomeSearchModel(
            pool: pool,
            filter: filter,
            messageSearch: messageSearch,
            projectMessageSearch: projectMessageSearch,
            initialQuery: "关键词"
        )
        await model.update()
        #expect(model.messageGroups.map(\.ref.conversationId) == ["lead"])
        #expect(model.projectMessageGroups.isEmpty)

        await model.updateProjectMessages()
        #expect(model.projectMessageGroups.map(\.ref.conversationId) == ["t-lead"])
        #expect(!model.isAwaitingProjectMessageResults)
    }
}
