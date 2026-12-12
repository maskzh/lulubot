import Foundation
import Testing
import LuluBotCore
import LuluBotDesign
import LuluBotKit
@testable import LuluBotClient

@MainActor
@Suite("对话历史分页")
struct ConversationHistoryPagingTests {
    private func completedTask(
        botId: String,
        index: Int,
        base: Date,
        reply: String? = nil,
        surfaceIds: [String]? = nil
    ) -> DispatchTask {
        DispatchTask(
            botId: botId,
            botName: "Bot",
            prompt: "\(index)",
            inboxDirPath: "",
            createdAt: base.addingTimeInterval(TimeInterval(index)),
            completedAt: base.addingTimeInterval(TimeInterval(index)),
            status: .completed,
            reply: reply.map { TaskReply(text: $0, createdAt: base.addingTimeInterval(TimeInterval(index)), surfaceIds: surfaceIds) }
        )
    }

    @Test("展开完本地窗口后从 server 前插更早一页，历史卡片可只读渲染")
    func loadsEarlierPageAndArchivedSurface() async {
        let botId = "bot-test"
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let model = BotConversationModel(botId: botId, fileExists: { _ in false }, showsReplyActions: false)
        let recent = (10..<60).map { completedTask(botId: botId, index: $0, base: base) }
        model.update(tasks: recent)

        // 先把本地 50 条全部展开
        model.loadMore()
        model.loadMore()
        #expect(model.hiddenCount == 0)
        #expect(model.hasEarlierMessages)

        let oldest = completedTask(botId: botId, index: 4, base: base, reply: "旧回复", surfaceIds: ["surf-old"])
        let pageTasks = (0..<5).map { index in
            index == 4 ? oldest : completedTask(botId: botId, index: index, base: base, reply: "旧回复 \(index)")
        }
        let surface = BotSurface(id: "surf-old", botId: botId, taskId: oldest.id, components: [])
        var requestedBefore: [String?] = []
        model.earlierHistoryLoader = { _, beforeTaskId, limit in
            requestedBefore.append(beforeTaskId)
            #expect(limit == EngineProtocol.historyPageSize)
            return TaskHistoryPage(tasks: pageTasks, surfaces: [surface], hasMore: false)
        }

        model.loadMore()
        while model.isLoadingEarlier {
            await Task.yield()
        }

        #expect(requestedBefore == [recent.first?.id])
        #expect(!model.hasEarlierMessages)
        #expect(model.displayRows.contains { $0.id == "u-\(oldest.id)" })
        #expect(model.displayRows.contains { $0.id == "surface-surf-old" })
        #expect(model.surface(id: "surf-old") == surface)
        #expect(model.isArchivedSurface(id: "surf-old"))
    }

    @Test("加载失败时保留按钮，允许再次尝试")
    func failedLoadKeepsButton() async {
        let botId = "bot-fail"
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let model = BotConversationModel(botId: botId, fileExists: { _ in false }, showsReplyActions: false)
        model.update(tasks: (0..<50).map { completedTask(botId: botId, index: $0, base: base) })
        model.loadMore()
        model.loadMore()
        model.earlierHistoryLoader = { _, _, _ in nil }

        model.loadMore()
        while model.isLoadingEarlier {
            await Task.yield()
        }

        #expect(model.hasEarlierMessages)
    }

    @Test("taskHistory 请求与应答可编解码")
    func taskHistoryCodableRoundTrip() throws {
        let requestFrame = ClientFrame(id: 7, request: .taskHistory(conversationId: "c-1", beforeTaskId: "t-1", limit: 50))
        let requestData = try JSONEncoder().encode(requestFrame)
        let decodedRequest = try JSONDecoder().decode(ClientFrame.self, from: requestData)
        guard case .taskHistory(let conversationId, let beforeTaskId, let limit) = decodedRequest.request else {
            Issue.record("应为 taskHistory 请求")
            return
        }
        #expect(conversationId == "c-1")
        #expect(beforeTaskId == "t-1")
        #expect(limit == 50)

        let page = TaskHistoryPage(tasks: [], surfaces: [], hasMore: true)
        let replyFrame = ServerFrame.reply(id: 7, .taskHistory(page))
        let replyData = try JSONEncoder().encode(replyFrame)
        let decodedReply = try JSONDecoder().decode(ServerFrame.self, from: replyData)
        guard case .reply(_, .taskHistory(let decodedPage)) = decodedReply else {
            Issue.record("应为 taskHistory 应答")
            return
        }
        #expect(decodedPage == page)
    }
}
