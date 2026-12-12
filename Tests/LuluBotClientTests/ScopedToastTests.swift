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

    @Test("新回复提示在该会话之外可见，并带点击跳转目标")
    func replyToastHiddenInItsConversation() {
        let session = makeSession()
        session.showReplyToast("Lulu：发布完成", conversationId: "bot-a")
        #expect(session.toast(visibleIn: nil) == "Lulu：发布完成")
        #expect(session.toast(visibleIn: "bot-b") == "Lulu：发布完成")
        #expect(session.toast(visibleIn: "bot-a") == nil)
        #expect(session.toastTapConversationId == "bot-a")
        session.toast = "发送失败"
        #expect(session.toastTapConversationId == nil)
    }

    @Test("提示事件带所属会话可往返编码；旧格式缺少会话字段时视为全局提示，旧客户端也能读新格式")
    func toastEventCompatibility() throws {
        let encoded = try JSONEncoder().encode(EngineEvent.toast("新话题", conversationId: "bot-a"))
        guard case .toast(let message, let conversationId) = try JSONDecoder().decode(EngineEvent.self, from: encoded) else {
            Issue.record("应解出 toast")
            return
        }
        #expect(message == "新话题" && conversationId == "bot-a")

        let legacy = Data(#"{"toast":{"_0":"旧 server 的提示"}}"#.utf8)
        guard case .toast(let legacyMessage, let legacyConversation) = try JSONDecoder().decode(EngineEvent.self, from: legacy) else {
            Issue.record("应解出 toast")
            return
        }
        #expect(legacyMessage == "旧 server 的提示" && legacyConversation == nil)

        // 旧客户端的事件只有 toast(String)：忽略多出来的会话字段
        enum LegacyEvent: Decodable { case toast(String) }
        guard case .toast(let old) = try JSONDecoder().decode(LegacyEvent.self, from: encoded) else { return }
        #expect(old == "新话题")
    }
}
