import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotKit

@MainActor
@Suite("提示按所属会话显示")
struct ScopedToastTests {
    private func makeSession() -> EngineSession {
        EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-none.sock"), kind: .mobile))
    }

    @Test("会话提示只在打开的正是该会话时显示")
    func conversationToastOnlyInItsConversation() {
        let session = makeSession()
        session.showToast("已开启新话题", conversationId: "bot-a")
        #expect(session.toast(visibleIn: "bot-a") == "已开启新话题")
        #expect(session.toast(visibleIn: "bot-b") == nil)
        #expect(session.toast(visibleIn: nil) == nil)
    }

    @Test("与会话无关的提示（含本机操作提示）在任何页面都显示")
    func globalToastEverywhere() {
        let session = makeSession()
        session.showToast("IM 连接失败", conversationId: nil)
        #expect(session.toast(visibleIn: "bot-b") == "IM 连接失败")
        #expect(session.toast(visibleIn: nil) == "IM 连接失败")
        session.showToast("已开启新话题", conversationId: "bot-a")
        session.toast = "发送失败"
        #expect(session.toast(visibleIn: "bot-b") == "发送失败")
    }

    @Test("应用内通知在所属会话之外可见，点开会话即隐藏；与轻提示互不覆盖")
    func noticeHiddenInItsConversation() {
        let session = makeSession()
        session.showNotice(InAppNotice(title: "Lulu", message: "发布完成", botId: "bot-a", conversationId: "bot-a"))
        #expect(session.notice(visibleIn: nil)?.message == "发布完成")
        #expect(session.notice(visibleIn: "bot-b")?.title == "Lulu")
        #expect(session.notice(visibleIn: "bot-a") == nil)
        session.toast = "发送失败"
        #expect(session.notice(visibleIn: nil)?.message == "发布完成")
        session.dismissNotice()
        #expect(session.notice == nil)
    }

    @Test("应用内通知按自身停留时长自动消失，新通知替换旧通知并重新计时")
    func noticeDismissesAfterItsDuration() async throws {
        let session = makeSession()
        session.showNotice(InAppNotice(message: "一", duration: .milliseconds(50)))
        session.showNotice(InAppNotice(message: "二", duration: .milliseconds(300)))
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.notice?.message == "二")
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.notice == nil)
    }

    @Test("提示事件带所属会话可往返编码；缺少会话字段时视为全局提示，且忽略额外字段")
    func toastEventCompatibility() throws {
        let encoded = try EngineProtocol.encode(EngineEvent.toast("新话题", conversationId: "bot-a"))
        guard case .toast(let message, let conversationId) = try EngineProtocol.decode(EngineEvent.self, from: encoded) else {
            Issue.record("应解出 toast")
            return
        }
        #expect(message == "新话题" && conversationId == "bot-a")

        let globalJSON = Data(#"{"event":"toast","data":{"message":"全局提示"}}"#.utf8)
        guard case .toast(let globalMessage, let globalConversation) = try EngineProtocol.decode(EngineEvent.self, from: globalJSON) else {
            Issue.record("应解出 toast")
            return
        }
        #expect(globalMessage == "全局提示" && globalConversation == nil)

        // 只读取 message 的旧模型应忽略多出来的 conversationId 字段
        struct MinimalToastEvent: Decodable {
            struct Payload: Decodable { let message: String }
            let event: String
            let data: Payload
        }
        let minimal = try EngineProtocol.decode(MinimalToastEvent.self, from: encoded)
        #expect(minimal.event == "toast" && minimal.data.message == "新话题")
    }
}
