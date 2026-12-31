import Foundation
import LuluBotCore
import Testing
@testable import LuluBotKit

@Suite("会话消息搜索协议")
struct MessageSearchTests {
    @Test("searchMessages 请求与应答可编解码")
    func searchMessagesCodableRoundTrip() throws {
        let requestFrame = ClientFrame(id: 9, request: .searchMessages(query: "归档", threadId: "bot-1", limit: 20, projectsOnly: true))
        let requestData = try EngineProtocol.encode(requestFrame)
        let decodedRequest = try EngineProtocol.decode(ClientFrame.self, from: requestData)
        guard case .searchMessages(let query, let conversationId, let limit, let projectsOnly) = decodedRequest.request else {
            Issue.record("应为 searchMessages 请求")
            return
        }
        #expect(query == "归档")
        #expect(conversationId == "bot-1")
        #expect(limit == 20)
        #expect(projectsOnly)
        // 默认范围不写 projectsOnly 字段，兼容旧服务端
        let defaultData = try EngineProtocol.encode(ClientFrame(id: 10, request: .searchMessages(query: "归档")))
        #expect(!(String(data: defaultData, encoding: .utf8) ?? "").contains("projectsOnly"))

        let hit = SearchMessageHit(
            taskId: "t-1",
            followUpId: "fu-1",
            role: "user",
            kind: "followup",
            sender: nil,
            text: "补充归档",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let page = SearchMessagesPage(
            conversations: [
                SearchConversationGroup(
                    conversationId: "bot-1",
                    name: "Lumi",
                    totalHits: 3,
                    hits: [hit]
                ),
            ],
            totalHits: 3,
            hasMore: true
        )
        let replyFrame = ServerFrame.reply(id: 9, .searchMessages(page))
        let replyData = try EngineProtocol.encode(replyFrame)
        let decodedReply = try EngineProtocol.decode(ServerFrame.self, from: replyData)
        guard case .reply(_, .searchMessages(let decodedPage)) = decodedReply else {
            Issue.record("应为 searchMessages 应答")
            return
        }
        #expect(decodedPage.totalHits == 3)
        #expect(decodedPage.hasMore)
        #expect(decodedPage.conversations.first?.name == "Lumi")
        #expect(decodedPage.conversations.first?.hits.first?.followUpId == "fu-1")
        #expect(decodedPage.conversations.first?.hits.first?.text == "补充归档")
        #expect(hit.jumpTarget == .followUp(taskId: "t-1", followUpId: "fu-1"))
    }

    @Test("回复命中映射到 reply 跳转目标，追问缺少 followUpId 时回退用户消息")
    func jumpTargetMapping() {
        let reply = SearchMessageHit(taskId: "t-2", role: "bot", kind: "reply", text: "回复", createdAt: Date())
        #expect(reply.jumpTarget == .reply(taskId: "t-2"))
        let prompt = SearchMessageHit(taskId: "t-3", role: "user", kind: "prompt", text: "问题", createdAt: Date())
        #expect(prompt.jumpTarget == .userMessage(taskId: "t-3"))
        let legacyFollowUp = SearchMessageHit(taskId: "t-4", role: "user", kind: "followup", text: "追问", createdAt: Date())
        #expect(legacyFollowUp.jumpTarget == .userMessage(taskId: "t-4"))
    }

    @Test("过程消息命中携带 postIndex 并映射到对应序号，缺失时回退正式回复")
    func postJumpTargetMapping() throws {
        let post = SearchMessageHit(taskId: "t-5", postIndex: 2, role: "bot", kind: "post", sender: "Lumi", text: "步骤三", createdAt: Date())
        #expect(post.jumpTarget == .post(taskId: "t-5", postIndex: 2))
        let legacyPost = SearchMessageHit(taskId: "t-6", role: "bot", kind: "post", text: "过程说明", createdAt: Date())
        #expect(legacyPost.jumpTarget == .reply(taskId: "t-6"))

        // 协议编解码保留 postIndex
        let page = SearchMessagesPage(
            conversations: [
                SearchConversationGroup(conversationId: "bot-1", name: "Lumi", totalHits: 1, hits: [post]),
            ],
            totalHits: 1,
            hasMore: false
        )
        let data = try EngineProtocol.encode(ServerFrame.reply(id: 1, .searchMessages(page)))
        let decoded = try EngineProtocol.decode(ServerFrame.self, from: data)
        guard case .reply(_, .searchMessages(let decodedPage)) = decoded else {
            Issue.record("应为 searchMessages 应答")
            return
        }
        #expect(decodedPage.conversations.first?.hits.first?.postIndex == 2)
    }
}
