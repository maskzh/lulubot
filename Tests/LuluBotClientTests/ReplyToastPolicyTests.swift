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

    @Test("提示文案为「Bot 名：摘要」，摘要为空时只显示 Bot 名")
    func messageJoinsNameAndSummary() {
        #expect(ReplyToastPolicy.message(botName: "Lulu", reply: "发布完成\n耗时 3 分钟") == "Lulu：发布完成 耗时 3 分钟")
        #expect(ReplyToastPolicy.message(botName: "Lulu", reply: " \n") == "Lulu")
        #expect(ReplyToastPolicy.message(botName: "Lulu", reply: String(repeating: "字", count: 70), limit: 4) == "Lulu：字字字字…")
    }

    @Test("连续回复只保留最新一条，不排队刷屏")
    func mergesToLatest() {
        let first = ReplyToastItem(conversationId: "bot-a", message: "A：一")
        let second = ReplyToastItem(conversationId: "bot-a", message: "A：二")
        let other = ReplyToastItem(conversationId: "bot-b", message: "B：三")
        #expect(ReplyToastPolicy.merge(pending: first, incoming: second) == second)
        #expect(ReplyToastPolicy.merge(pending: first, incoming: other) == other)
        #expect(ReplyToastPolicy.merge(pending: nil, incoming: first) == first)
    }
}
