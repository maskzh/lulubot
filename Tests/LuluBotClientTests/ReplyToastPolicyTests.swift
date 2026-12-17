import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@Suite("新回复应用内提示的判定")
struct ReplyToastPolicyTests {
    @Test("App 在前台且没在看的会话才弹")
    func presentsOnlyWhenNotViewingInForeground() {
        #expect(ReplyToastPolicy.shouldPresent(conversationId: "bot-a", visibleConversationId: nil, isForeground: true))
        #expect(ReplyToastPolicy.shouldPresent(conversationId: "bot-a", visibleConversationId: "bot-b", isForeground: true))
        #expect(!ReplyToastPolicy.shouldPresent(conversationId: "bot-a", visibleConversationId: "bot-a", isForeground: true))
        #expect(!ReplyToastPolicy.shouldPresent(conversationId: "bot-a", visibleConversationId: "bot-b", isForeground: false))
    }

    @Test("摘要折叠换行与多余空白，超长截断成一行")
    func summaryFitsOneLine() {
        #expect(ReplyToastPolicy.summary("  第一行\n\n第二行\t结束 ") == "第一行 第二行 结束")
        #expect(ReplyToastPolicy.summary(String(repeating: "字", count: 70), limit: 10) == String(repeating: "字", count: 10) + "…")
        #expect(ReplyToastPolicy.summary("  \n ") == "")
    }

    @Test("标题：单聊为 Bot 名，群聊为「群名 · Bot 名」")
    func titleIncludesGroup() {
        #expect(ReplyToastPolicy.title(botName: "Lulu", groupName: nil) == "Lulu")
        #expect(ReplyToastPolicy.title(botName: "Lulu", groupName: "发布群") == "发布群 · Lulu")
    }

    @Test("新回复通知比普通通知停留更久")
    func replyNoticeStaysLonger() {
        #expect(ReplyToastPolicy.duration > InAppNotice.defaultDuration)
    }

    @Test("全通知事件均生成对应的应用内通知文案且剥离 Markdown")
    func buildsNoticeForAllNotificationKinds() {
        let reply = ReplyToastPolicy.buildNotice(
            kind: .reply(summary: "**完成** [报告](https://example.com)"),
            botId: "bot-1",
            botName: "Lulu",
            groupName: nil,
            serverId: "srv-1",
            conversationId: "bot-1"
        )
        #expect(reply.title == "Lulu")
        #expect(reply.message == "完成 报告")
        #expect(reply.serverId == "srv-1")
        #expect(reply.conversationId == "bot-1")

        let proactiveWithLabel = ReplyToastPolicy.messageText(
            for: .proactivePost(label: "定时任务 · 早报", summary: "今天晴")
        )
        #expect(proactiveWithLabel.contains("早报"))
        #expect(proactiveWithLabel.contains("今天晴"))

        let proactiveNoLabel = ReplyToastPolicy.messageText(
            for: .proactivePost(label: nil, summary: "有新动态")
        )
        #expect(proactiveNoLabel.contains("有新动态"))

        let allUrgentKinds: [BotNotificationKind] = [
            .taskFailed(reason: "网络超时"),
            .question(title: "选哪一个？"),
            .blocked(prompt: BotBlockedPrompt(kind: .permission, message: "执行 git push")),
            .subagentBlocked(subagentName: "coder", message: "等待确认"),
            .scheduleFailed(scheduleId: "s1", scheduleName: "日报", reason: "启动失败"),
            .scheduleSessionBlocked(prompt: BotBlockedPrompt(kind: .auth, message: "需要登录")),
            .scheduleSessionError(message: "配额不足")
        ]
        for kind in allUrgentKinds {
            let text = ReplyToastPolicy.messageText(for: kind)
            #expect(!text.isEmpty)
        }
    }

    @Test("lulubot://open?conversation=<id> 深链解析")
    func parsesConversationDeepLink() throws {
        let valid = try #require(URL(string: "lulubot://open?conversation=bot-123"))
        #expect(ConversationDeepLink.parseConversationId(from: valid) == "bot-123")

        let encoded = try #require(URL(string: "LULUBOT://OPEN?conversation=bot%2Fabc%201"))
        #expect(ConversationDeepLink.parseConversationId(from: encoded) == "bot/abc 1")

        let empty = try #require(URL(string: "lulubot://open?conversation=%20%20"))
        #expect(ConversationDeepLink.parseConversationId(from: empty) == nil)

        let wrongHost = try #require(URL(string: "lulubot://share?conversation=bot-123"))
        #expect(ConversationDeepLink.parseConversationId(from: wrongHost) == nil)

        let wrongScheme = try #require(URL(string: "https://open?conversation=bot-123"))
        #expect(ConversationDeepLink.parseConversationId(from: wrongScheme) == nil)
    }

    @Test("FeatureSettings 兼容旧 JSON 缺省解码与 Bark 字段往返")
    func featureSettingsBarkCompatibility() throws {
        let legacy = Data("{}".utf8)
        let decoded = try EngineProtocol.decode(FeatureSettings.self, from: legacy)
        #expect(decoded.barkPushEnabled == false)
        #expect(decoded.barkPushURL == "")
        #expect(decoded.barkPushEncryptionKey == "")

        var updated = FeatureSettings()
        updated.barkPushEnabled = true
        updated.barkPushURL = "https://bark-worker.maskzh.workers.dev/testKey"
        updated.barkPushEncryptionKey = "1234567890abcdef"
        let encoded = try EngineProtocol.encode(updated)
        let roundTripped = try EngineProtocol.decode(FeatureSettings.self, from: encoded)
        #expect(roundTripped.barkPushEnabled == true)
        #expect(roundTripped.barkPushURL == "https://bark-worker.maskzh.workers.dev/testKey")
        #expect(roundTripped.barkPushEncryptionKey == "1234567890abcdef")
    }

    @Test("BotNotificationKind.proactivePost 与新 RPC 帧往返编解码")
    func proactiveNotificationAndRPCFrameCodable() throws {
        let kindWithLabel = BotNotificationKind.proactivePost(label: "定时任务 · 早报", summary: "早安")
        let kindData = try EngineProtocol.encode(kindWithLabel)
        let kindDecoded = try EngineProtocol.decode(BotNotificationKind.self, from: kindData)
        #expect(kindDecoded == kindWithLabel)

        let kindNoLabel = BotNotificationKind.proactivePost(label: nil, summary: "提醒")
        let noLabelDecoded = try EngineProtocol.decode(BotNotificationKind.self, from: try EngineProtocol.encode(kindNoLabel))
        #expect(noLabelDecoded == kindNoLabel)

        let presenceReq = EngineRequest.updateClientPresence(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: true,
            focusedConversationId: "bot-1"
        )
        let presenceData = try EngineProtocol.encode(ClientFrame(id: 7, request: presenceReq))
        let presenceFrame = try EngineProtocol.decode(ClientFrame.self, from: presenceData)
        if case .updateClientPresence(let platform, let isActive, let focused) = presenceFrame.request {
            #expect(platform == "macos")
            #expect(isActive == true)
            #expect(focused == "bot-1")
        } else {
            Issue.record("updateClientPresence 解码失败")
        }

        let testPushReq = EngineRequest.testBarkPush(url: "https://api.day.app/demo", encryptionKey: "1234567890abcdef")
        let testPushData = try EngineProtocol.encode(ClientFrame(id: 8, request: testPushReq))
        let testPushFrame = try EngineProtocol.decode(ClientFrame.self, from: testPushData)
        if case .testBarkPush(let url, let encryptionKey) = testPushFrame.request {
            #expect(url == "https://api.day.app/demo")
            #expect(encryptionKey == "1234567890abcdef")
        } else {
            Issue.record("testBarkPush 解码失败")
        }
    }
}
