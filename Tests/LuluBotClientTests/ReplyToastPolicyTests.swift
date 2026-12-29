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

    @Test("标题：默认话题为 Bot 名，其他话题为「话题名 · Bot 名」")
    func titleIncludesThreadTitle() {
        #expect(ReplyToastPolicy.title(botName: "Lulu", threadTitle: nil) == "Lulu")
        #expect(ReplyToastPolicy.title(botName: "Lulu", threadTitle: "发布话题") == "发布话题 · Lulu")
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
            threadTitle: nil,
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

    @Test("结构化深链解析会话与项目上下文，并兼容既有仅会话调用")
    func parsesStructuredDeepLinkTargets() throws {
        let conversationOnly = try #require(URL(string: "lulubot://open?conversation=bot-1"))
        #expect(ConversationDeepLink.parse(from: conversationOnly) == ConversationDeepLink.Target(conversationId: "bot-1", projectId: nil))
        #expect(ConversationDeepLink.parseConversationId(from: conversationOnly) == "bot-1")

        let withProject = try #require(URL(string: "lulubot://open?conversation=thread%2F1&project=prj%2F1"))
        #expect(ConversationDeepLink.parse(from: withProject) == ConversationDeepLink.Target(conversationId: "thread/1", projectId: "prj/1"))

        let projectOnly = try #require(URL(string: "lulubot://open?project=prj-1"))
        #expect(ConversationDeepLink.parse(from: projectOnly) == ConversationDeepLink.Target(conversationId: nil, projectId: "prj-1"))
        #expect(ConversationDeepLink.parseConversationId(from: projectOnly) == nil)

        let emptyProject = try #require(URL(string: "lulubot://open?conversation=bot-1&project=%20"))
        #expect(ConversationDeepLink.parse(from: emptyProject) == ConversationDeepLink.Target(conversationId: "bot-1", projectId: nil))

        let allEmpty = try #require(URL(string: "lulubot://open?conversation=%20&project="))
        #expect(ConversationDeepLink.parse(from: allEmpty) == nil)
        #expect(ConversationDeepLink.parse(from: try #require(URL(string: "lulubot://share?conversation=bot-1"))) == nil)
        #expect(ConversationDeepLink.parse(from: try #require(URL(string: "https://open?conversation=bot-1"))) == nil)
    }

    @Test("深链兼容 lulu scheme，解析 server 参数并可经 openURL 转义往返")
    func parsesLuluSchemeServerAndBuildsOpenURL() throws {
        let legacy = try #require(URL(string: "lulu://open?conversation=bot-123"))
        #expect(ConversationDeepLink.parseConversationId(from: legacy) == "bot-123")
        #expect(ConversationDeepLink.parse(from: legacy) == ConversationDeepLink.Target(conversationId: "bot-123"))

        let withServer = try #require(
            URL(string: "lulubot://open?conversation=thread-1&project=prj-1&server=Mac-Mini.TS.net%3A7788")
        )
        #expect(
            ConversationDeepLink.parse(from: withServer)
                == ConversationDeepLink.Target(conversationId: "thread-1", projectId: "prj-1", serverId: "Mac-Mini.TS.net:7788")
        )

        let legacyProject = try #require(URL(string: "lulu://open?project=prj-1&server=local"))
        #expect(
            ConversationDeepLink.parse(from: legacyProject)
                == ConversationDeepLink.Target(projectId: "prj-1", serverId: "local")
        )

        let conversationURL = try #require(
            ConversationDeepLink.openURL(conversationId: "bot/abc 1", serverId: "remote:7788")
        )
        #expect(conversationURL.scheme == "lulubot")
        #expect(conversationURL.host == "open")
        #expect(
            ConversationDeepLink.parse(from: conversationURL)
                == ConversationDeepLink.Target(conversationId: "bot/abc 1", serverId: "remote:7788")
        )

        let projectURL = try #require(ConversationDeepLink.openURL(projectId: "prj/1", serverId: "local"))
        #expect(
            ConversationDeepLink.parse(from: projectURL)
                == ConversationDeepLink.Target(projectId: "prj/1", serverId: "local")
        )

        #expect(ConversationDeepLink.openURL() == nil)
        #expect(ConversationDeepLink.openURL(conversationId: "", projectId: nil) == nil)
        #expect(ConversationDeepLink.openURL(serverId: "local") == nil)
    }

    @Test("ServerSettings 兼容缺省解码且包含远程访问、Bark 开关与语音转文字提供商字段")
    func serverSettingsCompatibility() throws {
        let decoded = try EngineProtocol.decode(ServerSettings.self, from: Data("{}".utf8))
        #expect(decoded.enableRemoteAccess == false)
        #expect(decoded.barkPushEnabled == false)
        #expect(decoded.speechToTextProvider == .deepseek)
        #expect(decoded.deepseekEnabled == true)
        #expect(decoded.deepseekBaseURL == "")
        #expect(decoded.magpieEnabled == false)
        #expect(decoded.magpieBaseURL == "")

        let unknown = try EngineProtocol.decode(ServerSettings.self, from: Data("{\"speechToTextProvider\":\"future\"}".utf8))
        #expect(unknown.speechToTextProvider == .deepseek)

        var updated = ServerSettings()
        updated.enableRemoteAccess = true
        updated.barkPushEnabled = true
        updated.speechToTextProvider = .magpie
        updated.deepseekBaseURL = "https://proxy.example.com/v1"
        updated.magpieEnabled = true
        updated.magpieBaseURL = "http://127.0.0.1:3425"
        let roundTripped = try EngineProtocol.decode(ServerSettings.self, from: try EngineProtocol.encode(updated))
        #expect(roundTripped == updated)
        let object = try #require(try JSONSerialization.jsonObject(with: EngineProtocol.encode(updated)) as? [String: Any])
        #expect(Set(object.keys) == ["enableRemoteAccess", "barkPushEnabled", "speechToTextProvider", "deepseekEnabled", "deepseekBaseURL", "magpieEnabled", "magpieBaseURL"])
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

        // deleteBot 兼容默认省略 purgeData 与显式 purgeData=true 两种编码
        let sampleBot = Bot(id: "b-del", name: "测试Bot", agentId: "claude-code", workspacePath: "/tmp/b-del")
        let defaultDeleteData = try EngineProtocol.encode(ClientFrame(id: 9, request: .deleteBot(sampleBot)))
        let defaultDeleteJSON = try #require(try JSONSerialization.jsonObject(with: defaultDeleteData) as? [String: Any])
        let defaultParams = try #require(defaultDeleteJSON["params"] as? [String: Any])
        #expect(defaultParams["purgeData"] == nil)
        let defaultDeleteFrame = try EngineProtocol.decode(ClientFrame.self, from: defaultDeleteData)
        if case .deleteBot(let decodedBot, let purgeData) = defaultDeleteFrame.request {
            #expect(decodedBot.id == sampleBot.id)
            #expect(purgeData == false)
        } else {
            Issue.record("deleteBot 默认解码失败")
        }

        let purgeDeleteData = try EngineProtocol.encode(ClientFrame(id: 10, request: .deleteBot(sampleBot, purgeData: true)))
        let purgeDeleteFrame = try EngineProtocol.decode(ClientFrame.self, from: purgeDeleteData)
        if case .deleteBot(let decodedBot, let purgeData) = purgeDeleteFrame.request {
            #expect(decodedBot.id == sampleBot.id)
            #expect(purgeData == true)
        } else {
            Issue.record("deleteBot purgeData=true 解码失败")
        }
    }
}
