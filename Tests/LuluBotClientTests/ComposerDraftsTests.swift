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
        #expect(drafts.quoteReply(taskId: "t1", text: "  原回复  ", for: "b1"))
        #expect(drafts.quoteReply(taskId: "t1", text: "原回复", for: "b1"))
        let tokens = drafts.draft(for: "b1").segments.inlineTokens
        #expect(tokens.count == 1)
        #expect(tokens.first?.kind == .quote)
        #expect(drafts.context(for: "b1").quotedMessages.map(\.text) == ["原回复"])
        #expect(!drafts.quoteReply(taskId: "t2", text: "  ", for: "b1"))
    }

    @Test("移除胶囊同时清掉对应上下文载荷")
    func removeTokenPrunesContext() throws {
        let drafts = ComposerDrafts()
        let item = ContextAttachment(kind: .image, displayName: "a.png", pathOrURL: "/tmp/a.png")
        drafts.addAttachment(item, for: "b1")
        drafts.quoteReply(taskId: "t1", text: "回复", for: "b1")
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
        drafts.quoteReply(taskId: "t1", text: "回复", for: "g1")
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
        drafts.quoteReply(taskId: "t1", text: "原回复", for: "b1")
        #expect(drafts.editableText(for: "b1") == "")
        drafts.setEditableText("看看这张图", for: "b1")
        drafts.addAttachment(ContextAttachment(kind: .image, displayName: "photo2.jpg", pathOrURL: "/tmp/photo2.jpg"), for: "b1")
        #expect(drafts.editableText(for: "b1") == "看看这张图")
    }
}
