import Foundation
import Testing
import LuluBotCore
@testable import LuluBotClient

@Suite("macOS 系统通知跨服路由")
struct SystemNotificationRouteTests {
    @Test("通知标识按复合键归组，userInfo 只存 serverId 与会话 id，点击可还原到同一会话")
    func roundTripsConversationRef() throws {
        let ref = ConversationRef(serverId: "Mac-Mini.TS.net:7788", conversationId: "grp-1")
        let route = SystemNotificationRoute(ref: ref)
        #expect(route.identifierPrefix == "lulubot.mac-mini.ts.net:7788|grp-1.")
        #expect(route.identifier("reply") == "lulubot.mac-mini.ts.net:7788|grp-1.reply")
        #expect(route.threadIdentifier == "bot-mac-mini.ts.net:7788|grp-1")
        #expect(route.userInfo["botId"] == "grp-1")
        #expect(route.userInfo["serverId"] == "mac-mini.ts.net:7788")

        let restored = try #require(SystemNotificationRoute.target(fromUserInfo: route.userInfo))
        #expect(restored == ref)
        #expect(restored.conversationId == "grp-1")
    }

    @Test("旧通知缺少 serverId 时按本机处理，缺少会话 id 时返回 nil")
    func handlesLegacyUserInfo() throws {
        let legacy = try #require(SystemNotificationRoute.target(fromUserInfo: ["botId": "bot-1"]))
        #expect(legacy == ConversationRef(serverId: ServerIdentifier.local, conversationId: "bot-1"))
        #expect(SystemNotificationRoute.target(fromUserInfo: ["serverId": "remote:7788"]) == nil)
        #expect(SystemNotificationRoute.target(fromUserInfo: [:]) == nil)
    }

    @Test("项目会话的独立窗口目标一律路由到项目独立两栏窗口并选中该会话，私聊会话走 Bot 独立窗口")
    func standaloneWindowRoutePrefersProjectWindowForProjectSession() {
        let ref = ConversationRef(serverId: "remote:7788", conversationId: "thread-1")
        #expect(
            ConversationStandaloneRoute.resolve(ref: ref, projectId: "prj-1")
                == .projectWindow(
                    ProjectHomeRef(serverId: "remote:7788", projectId: "prj-1"),
                    conversation: ref
                )
        )
        #expect(ConversationStandaloneRoute.resolve(ref: ref, projectId: nil) == .conversationWindow(ref))
        #expect(ConversationStandaloneRoute.resolve(ref: ref, projectId: "") == .conversationWindow(ref))
    }
}
