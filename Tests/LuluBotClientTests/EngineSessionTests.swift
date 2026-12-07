import Foundation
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

    @Test("pause 后即使 remoteConnected 仍保留 true，isConnectionReady 也必须为 false，防止提前消费分享队列")
    func pauseMakesConnectionNotReadyDespiteStaleRemoteFlag() async throws {
        // 模拟远端连接：pause 后 client.isReady == false，isConnectionReady 必须为 false
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .mobile)
        let session = EngineSession(client: client)
        session.start()
        defer { client.stop() }
        client.pause()
        #expect(!client.isReady)
        #expect(!session.isConnectionReady)
    }

    @Test("草稿发送遇到连接断开时返回 false、保留草稿内容且不残留发送中状态")
    func submitDraftPreservesDraftOnDisconnect() async {
        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-disconnect-\(UUID().uuidString).sock"), kind: .mobile)
        let session = EngineSession(client: client)
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        session.drafts.setEditableText("分享的消息", for: bot.id)
        session.start()

        let task = Task { await session.submitDraft(to: .bot(bot)) }
        try? await Task.sleep(for: .milliseconds(50))
        client.stop()
        let sent = await task.value

        #expect(!sent)
        #expect(session.sendingConversationIds.isEmpty)
        #expect(session.drafts.editableText(for: bot.id) == "分享的消息")
        #expect(session.toast?.isEmpty == false)
    }
}
