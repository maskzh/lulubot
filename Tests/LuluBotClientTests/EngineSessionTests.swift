import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("连接会话的共用操作")
struct EngineSessionTests {
    @Test("草稿为空时发送只提示，不进入发送中")
    func submitEmptyDraftShowsToast() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-none.sock"), kind: .mobile))
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        await session.submitDraft(to: .bot(bot))
        #expect(session.toast == L("请输入指令或附加内容", "Enter a message or attach content"))
        #expect(session.sendingConversationIds.isEmpty)
    }
}
