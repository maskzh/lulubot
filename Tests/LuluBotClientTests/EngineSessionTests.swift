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

    @Test("远程会话主动重连时先切为连接中，连不上时明确回报断开而不卡死转圈")
    func remoteReconnectTransitionsToConnectingThenDisconnected() async throws {
        // 指向不可达的本地端口：启动后立刻失败，主动 reconnect 应先置 nil 并在失败后回到 false
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .mobile)
        let session = EngineSession(client: client)
        session.start()
        defer { client.stop() }
        session.reconnect()
        #expect(session.remoteConnected == nil)
        let deadline = ContinuousClock.now + .seconds(2)
        while session.remoteConnected != false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.remoteConnected == false)
    }
}
