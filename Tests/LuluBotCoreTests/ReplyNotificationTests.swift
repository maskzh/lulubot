import Foundation
import Testing
@testable import LuluBotCore

@Suite("回复通知：只通知桌面端直接面向用户的回复")
struct ReplyNotificationTests {
    @Test("桌面端发起的回复通知；Bot 间协作与飞书等 IM 消息的回复不通知（已在 IM 里回过）")
    func notifiesOnlyDesktopReplies() {
        let desktop = DispatchTask(botId: "b", botName: "B", prompt: "hi", threadId: "b")
        #expect(desktop.notifiesReply)
        var fromBot = desktop
        fromBot.fromBotId = "other"
        #expect(!fromBot.notifiesReply)
        var fromIM = desktop
        fromIM.imSource = IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "c", messageId: "m", chatType: .direct)
        #expect(!fromIM.notifiesReply)
    }

    @Test("通知点开的窗口默认主窗口，旧设置文件缺字段时也取默认")
    func notificationOpenTargetDefaults() throws {
        #expect(ClientPreferences().notificationOpensIn == .mainWindow)
        let decoded = try JSONDecoder().decode(ClientPreferences.self, from: Data("{}".utf8))
        #expect(decoded.notificationOpensIn == .mainWindow)
    }
}
