import Foundation
import Testing
@testable import LuluBotClient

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
}
