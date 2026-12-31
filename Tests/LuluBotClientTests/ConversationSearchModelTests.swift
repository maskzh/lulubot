import Foundation
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit
import Testing

@MainActor
private final class SearchMockConversationModels: ServerConversationModels {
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
@Suite("跨服务器会话搜索状态机")
struct ConversationSearchModelTests {
    private typealias Model = ConversationSearchModel<SearchMockConversationModels>

    private func connection(address: String) -> ServerConnection<SearchMockConversationModels> {
        let endpoint = ServerIdentifier.endpoint(for: address)!
        return ServerConnection<SearchMockConversationModels>(
            address: address,
            endpoint: endpoint,
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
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

    @Test("空查询立即重置状态，不再发起请求")
    func emptyQueryResets() async {
        var calls = 0
        let model = Model(
            debounce: .zero,
            search: { _, _ in
                calls += 1
                return nil
            },
            isConnected: { _ in true }
        )
        await model.update(query: "   ", connections: [connection(address: "a.local:7788")])
        #expect(calls == 0)
        #expect(model.resultsQuery.isEmpty)
        #expect(model.groups.isEmpty)
        #expect(!model.isSearching)
    }

    @Test("并发搜索已连接服务器，结果按最近命中时间倒序分组并带出 Bot 头像")
    func searchesConnectedServersAndSortsGroups() async {
        let first = connection(address: "a.local:7788")
        let second = connection(address: "b.local:7788")
        let offline = connection(address: "c.local:7788")
        let bot = Bot(id: "bot-a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        first.session.mirror.apply(.bots([bot]))

        var searchedIds: [String] = []
        let model = Model(
            debounce: .milliseconds(1),
            search: { connection, _ in
                searchedIds.append(connection.id)
                if connection.id == first.id { return self.page([("bot-a", seconds: 100)]) }
                if connection.id == second.id { return self.page([("bot-b", seconds: 200)]) }
                return self.page([("bot-c", seconds: 300)])
            },
            isConnected: { $0.id != offline.id }
        )
        let rawQuery = "  hello  "
        await model.update(query: rawQuery, connections: [first, second, offline])

        #expect(Set(searchedIds) == Set([first.id, second.id]))
        #expect(model.resultsQuery == "hello")
        #expect(model.groups.map(\.id) == [
            "\(second.id)|bot-b",
            "\(first.id)|bot-a",
        ])
        guard case .bot(let avatarBot) = model.groups.last?.avatar else {
            Issue.record("应匹配到 Bot 头像")
            return
        }
        #expect(avatarBot.id == "bot-a")
        #expect(model.groups.last?.totalHits == 1)
        #expect(!model.isSearching)
    }

    @Test("同一查询与范围命中缓存不重复请求，范围变化时重新搜索")
    func cachesByQueryAndScope() async {
        let first = connection(address: "a.local:7788")
        let second = connection(address: "b.local:7788")
        var calls = 0
        let model = Model(
            debounce: .zero,
            search: { _, _ in
                calls += 1
                return self.page([])
            },
            isConnected: { _ in true }
        )
        await model.update(query: "hello", connections: [first])
        await model.update(query: " hello ", connections: [first])
        #expect(calls == 1)

        await model.update(query: "hello", connections: [second])
        #expect(calls == 2)
        #expect(model.resultsQuery == "hello")
    }

    @Test("旧代次请求晚到也不覆盖新查询结果")
    func staleGenerationIsDiscarded() async {
        let first = connection(address: "a.local:7788")
        let model = Model(
            debounce: .milliseconds(1),
            search: { _, query in
                if query == "old" {
                    try? await Task.sleep(for: .milliseconds(80))
                    return self.page([("old-bot", seconds: 10)])
                }
                return self.page([("new-bot", seconds: 20)])
            },
            isConnected: { _ in true }
        )
        let oldTask = Task { await model.update(query: "old", connections: [first]) }
        try? await Task.sleep(for: .milliseconds(20))
        let newTask = Task { await model.update(query: "new", connections: [first]) }
        await newTask.value
        #expect(model.resultsQuery == "new")
        await oldTask.value
        #expect(model.resultsQuery == "new")
        #expect(model.groups.map(\.id) == ["\(first.id)|new-bot"])
        #expect(!model.isSearching)
    }

    @Test("消息搜索保留私聊与项目话题并标注所属项目，过滤系统后台话题")
    func filtersProjectConversations() async {
        let first = connection(address: "a.local:7788")
        let mirror = first.session.mirror
        let lead = Bot(id: "lead", name: "Lead", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
        let role = Bot(id: "role", name: "Role", agentId: "codex", workspacePath: "/tmp/role", projectId: "prj-1")
        let project = Project(id: "prj-1", name: "项目", leadBotId: "lead", status: .active)
        let privateThread = BotThread(id: "lead", botId: "lead", title: "Lead", kind: .default)
        let projectThread = BotThread(id: "t-lead", botId: "lead", projectId: "prj-1", title: "项目话题", kind: .user)
        let roleThread = BotThread(id: "role", botId: "role", projectId: "prj-1", title: "Role", kind: .default)
        let backgroundThread = BotThread(id: "bg", botId: "lead", title: "后台", kind: .schedule)
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [privateThread, projectThread, roleThread, backgroundThread], removedIds: [])))

        let model = Model(
            debounce: .zero,
            search: { _, _ in
                self.page([
                    ("lead", seconds: 500), ("t-lead", seconds: 400), ("role", seconds: 300),
                    ("bg", seconds: 200), ("closed-private", seconds: 100),
                ])
            },
            isConnected: { _ in true }
        )
        await model.update(query: "关键词", connections: [first])
        #expect(model.groups.map(\.ref.conversationId) == ["lead", "t-lead", "role", "closed-private"])
        #expect(model.groups.map(\.projectId) == [nil, "prj-1", "prj-1", nil])
    }
}
