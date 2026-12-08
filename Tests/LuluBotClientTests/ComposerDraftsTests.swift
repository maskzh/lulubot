import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@MainActor
@Suite("共享输入草稿：引用、胶囊与附件")
struct ComposerDraftsTests {
    @Test("引用回复插入引用胶囊并记入上下文，重复引用不叠加")
    func quoteReplyInsertsTokenOnce() {
        let drafts = ComposerDrafts()
        drafts.setPlainText("看看", for: "b1")
        #expect(drafts.quoteMessage(taskId: "t1", text: "  原回复  ", for: "b1"))
        #expect(drafts.quoteMessage(taskId: "t1", text: "原回复", for: "b1"))
        let tokens = drafts.draft(for: "b1").segments.inlineTokens
        #expect(tokens.count == 1)
        #expect(tokens.first?.kind == .quote)
        #expect(tokens.first?.quoteJumpTarget == .reply(taskId: "t1"))
        #expect(drafts.context(for: "b1").quotedMessages.map(\.text) == ["原回复"])
        #expect(!drafts.quoteMessage(taskId: "t2", text: "  ", for: "b1"))
    }

    @Test("引用用户主消息、单聊追发与群聊用户发言：精准跳转、独立去重且拦截空内容")
    func quoteUserMessagesAndFollowUps() throws {
        let drafts = ComposerDrafts()
        #expect(drafts.quoteMessage(taskId: "t1", source: .user, text: "请帮我查一下日志", for: "b1"))
        #expect(drafts.quoteMessage(taskId: "t1", source: .user, followUpId: "fu1", text: "顺便看下错误码", for: "b1"))
        #expect(drafts.quoteMessage(taskId: "t1", source: .reply, text: "已查到异常", for: "b1"))
        // 同一条用户消息与追发重复引用不叠加
        #expect(drafts.quoteMessage(taskId: "t1", source: .user, text: "请帮我查一下日志", for: "b1"))
        #expect(drafts.quoteMessage(taskId: "t1", source: .user, followUpId: "fu1", text: "顺便看下错误码", for: "b1"))
        // 空内容拦截
        #expect(!drafts.quoteMessage(taskId: "t2", source: .user, text: " \n\t ", for: "b1"))

        let tokens = drafts.draft(for: "b1").segments.inlineTokens
        #expect(tokens.count == 3)
        #expect(tokens.map(\.quoteJumpTarget) == [
            .userMessage(taskId: "t1"),
            .followUp(taskId: "t1", followUpId: "fu1"),
            .reply(taskId: "t1")
        ])
        let quotes = drafts.context(for: "b1").quotedMessages
        #expect(quotes.count == 3)
        #expect(quotes[0].source == .user && quotes[0].followUpId == nil)
        #expect(quotes[1].source == .user && quotes[1].followUpId == "fu1")
        #expect(quotes[2].source == .reply && quotes[2].followUpId == nil)

        // 群聊用户发言同样走 .user 来源并可正常编解码
        #expect(drafts.quoteMessage(taskId: "gp1", source: .user, text: "@Lulu 看看这个方案", for: "g1"))
        let encoded = try JSONEncoder().encode(drafts.context(for: "g1").quotedMessages)
        let decoded = try JSONDecoder().decode([QuotedMessage].self, from: encoded)
        #expect(decoded.first?.source == .user)
        #expect(decoded.first?.jumpTarget == .userMessage(taskId: "gp1"))
    }

    @Test("移除胶囊同时清掉对应上下文载荷")
    func removeTokenPrunesContext() throws {
        let drafts = ComposerDrafts()
        let item = ContextAttachment(kind: .image, displayName: "a.png", pathOrURL: "/tmp/a.png")
        drafts.addAttachment(item, for: "b1")
        drafts.quoteMessage(taskId: "t1", text: "回复", for: "b1")
        #expect(drafts.context(for: "b1").attachments.count == 1)
        let token = try #require(drafts.draft(for: "b1").segments.inlineTokens.first { $0.contextKey == item.id })
        drafts.removeInlineToken(id: token.id, for: "b1")
        #expect(drafts.context(for: "b1").attachments.isEmpty)
        #expect(drafts.context(for: "b1").quotedMessages.count == 1)
        #expect(drafts.draft(for: "b1").segments.inlineTokens.map(\.kind) == [.quote])
    }

    @Test("清空后 revision 递增、上下文清空；各会话互不影响")
    func clearIsPerConversation() {
        let drafts = ComposerDrafts()
        drafts.setPlainText("一", for: "b1")
        drafts.setPlainText("二", for: "b2")
        let revision = drafts.draft(for: "b1").revision
        drafts.clear(for: "b1", revision: revision)
        #expect(drafts.draft(for: "b1").segments.isEmpty)
        #expect(drafts.draft(for: "b1").revision == revision + 1)
        #expect(drafts.draft(for: "b2").segments.plainText == "二")
        #expect(!drafts.hasContent(for: "b1"))
        #expect(drafts.hasContent(for: "b2"))
    }

    @Test("纯文本输入框编辑文字时保留胶囊，@ 候选能替换正在输入的 @query")
    func editableTextKeepsTokens() {
        let drafts = ComposerDrafts()
        drafts.quoteMessage(taskId: "t1", text: "回复", for: "g1")
        drafts.setEditableText("问一下 @运", for: "g1")
        #expect(drafts.draft(for: "g1").activeMentionQuery?.query == "运")
        let item = MentionItem(id: "bot:b2", category: .bot, title: "运维", subtitle: "", symbol: "person", referenceName: "运维")
        drafts.insertInlineToken(InlineToken.fromMention(item), replacingActiveQuery: true, for: "g1")
        #expect(drafts.draft(for: "g1").segments.inlineTokens.map(\.kind) == [.quote, .bot])
        #expect(drafts.editableText(for: "g1").trimmingCharacters(in: .whitespaces) == "问一下")
        #expect(drafts.context(for: "g1").quotedMessages.count == 1)
    }

    @Test("纯文本模式（iOS 胶囊另行展示）添加附件或引用时，输入框不额外追加空格")
    func separateChipsModeDoesNotAppendSpaces() {
        let drafts = ComposerDrafts(separatesInlineTokensWithSpace: false)
        let item = ContextAttachment(kind: .image, displayName: "photo.jpg", pathOrURL: "/tmp/photo.jpg")
        drafts.addAttachment(item, for: "b1")
        #expect(drafts.editableText(for: "b1") == "")
        drafts.quoteMessage(taskId: "t1", text: "原回复", for: "b1")
        #expect(drafts.editableText(for: "b1") == "")
        drafts.setEditableText("看看这张图", for: "b1")
        drafts.addAttachment(ContextAttachment(kind: .image, displayName: "photo2.jpg", pathOrURL: "/tmp/photo2.jpg"), for: "b1")
        #expect(drafts.editableText(for: "b1") == "看看这张图")
    }
}
