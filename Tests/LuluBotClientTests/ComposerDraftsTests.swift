import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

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
        #expect(drafts.attachments(for: "b1").quotedMessages.map(\.text) == ["原回复"])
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
        let quotes = drafts.attachments(for: "b1").quotedMessages
        #expect(quotes.count == 3)
        #expect(quotes[0].source == .user && quotes[0].followUpId == nil)
        #expect(quotes[1].source == .user && quotes[1].followUpId == "fu1")
        #expect(quotes[2].source == .reply && quotes[2].followUpId == nil)

        // 群聊用户发言同样走 .user 来源并可正常编解码
        #expect(drafts.quoteMessage(taskId: "gp1", source: .user, text: "@Lulu 看看这个方案", for: "g1"))
        let encoded = try JSONEncoder().encode(drafts.attachments(for: "g1").quotedMessages)
        let decoded = try JSONDecoder().decode([QuotedMessage].self, from: encoded)
        #expect(decoded.first?.source == .user)
        #expect(decoded.first?.jumpTarget == .userMessage(taskId: "gp1"))
    }

    @Test("移除胶囊同时清掉对应附件")
    func removeTokenPrunesContext() throws {
        let drafts = ComposerDrafts()
        let item = AttachmentItem(kind: .image, displayName: "a.png", pathOrURL: "/tmp/a.png")
        drafts.addAttachment(item, for: "b1")
        drafts.quoteMessage(taskId: "t1", text: "回复", for: "b1")
        #expect(drafts.attachments(for: "b1").items.count == 1)
        let token = try #require(drafts.draft(for: "b1").segments.inlineTokens.first { $0.attachmentKey == item.id })
        drafts.removeInlineToken(id: token.id, for: "b1")
        #expect(drafts.attachments(for: "b1").items.isEmpty)
        #expect(drafts.attachments(for: "b1").quotedMessages.count == 1)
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

    @Test("内联编辑回写保留胶囊与 @ 替换，删除胶囊自动清理上下文且不递增 revision")
    func syncFromEditorAndMentionReplacement() throws {
        let drafts = ComposerDrafts()
        let item = AttachmentItem(kind: .image, displayName: "photo.jpg", pathOrURL: "/tmp/photo.jpg")
        drafts.addAttachment(item, for: "g1")
        drafts.quoteMessage(taskId: "t1", text: "回复", for: "g1")

        let revisionBeforeTyping = drafts.draft(for: "g1").revision
        let quoteToken = try #require(drafts.draft(for: "g1").segments.inlineTokens.first { $0.kind == .quote })
        // 模拟用户在编辑器里删掉了图片胶囊，并继续输入 `@运`
        drafts.syncFromEditor([.token(quoteToken), .text(" 问一下 @运")], for: "g1")
        #expect(drafts.draft(for: "g1").revision == revisionBeforeTyping)
        #expect(drafts.attachments(for: "g1").items.isEmpty)
        #expect(drafts.attachments(for: "g1").quotedMessages.count == 1)
        #expect(drafts.draft(for: "g1").activeMentionQuery?.query == "运")

        // 选中 `@` 候选插入胶囊：替换 `@运`、递增 revision，不再自动补空格（间距由胶囊外留白提供）
        let mention = MentionItem(id: "bot:b2", category: .bot, title: "运维", subtitle: "", symbol: "person", referenceName: "运维")
        drafts.insertInlineToken(InlineToken.fromMention(mention), replacingActiveQuery: true, for: "g1")
        #expect(drafts.draft(for: "g1").revision == revisionBeforeTyping + 1)
        #expect(drafts.draft(for: "g1").segments.inlineTokens.map(\.kind) == [.quote, .bot])
        guard case .token(let inserted) = drafts.draft(for: "g1").segments.last else {
            Issue.record("末尾应是刚插入的胶囊，不再补空格")
            return
        }
        #expect(inserted.kind == .bot)
        #expect(drafts.draft(for: "g1").segments.dropLast().last == .text(" 问一下 "))
        #expect(drafts.attachments(for: "g1").quotedMessages.count == 1)
    }

    @Test("插入标签不在前后补空格，草稿保持用户看到的样子")
    func insertTokenAddsNoSpaces() {
        let drafts = ComposerDrafts()
        let token = InlineToken(kind: .memory, title: "记忆", symbol: "brain", referenceName: "记忆")
        drafts.setPlainText("请用", for: "b1")
        drafts.insertInlineToken(token, for: "b1")
        #expect(drafts.draft(for: "b1").segments == [.text("请用"), .token(token)])
        // 标签后直接打字：草稿里紧贴，发出去的文本补分隔
        drafts.syncFromEditor([.text("请用"), .token(token), .text("记一下")], for: "b1")
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        guard case .dispatchUserMessage(_, let prompt, let displayPrompt, let sent, _, _) = ComposerDrafts.request(
            to: .bot(bot), segments: drafts.draft(for: "b1").segments, catalog: []
        ) else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(displayPrompt == "请用 @记忆 记一下")
        #expect(prompt.hasSuffix("请用 @记忆 记一下"))
        #expect(sent == [.text("请用"), .token(token), .text("记一下")])
    }

    @Test("标签后输入 @ 触发符不补空格，仍能识别正在输入的提及")
    func textTriggerAfterTokenAddsNoSpace() {
        let drafts = ComposerDrafts()
        let token = InlineToken(kind: .memory, title: "记忆", symbol: "brain", referenceName: "记忆")
        drafts.insertInlineToken(token, for: "b1")
        drafts.appendTextTrigger("@", for: "b1")
        #expect(drafts.draft(for: "b1").segments == [.token(token), .text("@")])
        #expect(drafts.draft(for: "b1").activeMentionQuery?.query == "")
        // 文字后面仍补空格，保证 @ 位于词首
        drafts.setPlainText("看看", for: "b2")
        drafts.appendTextTrigger("@", for: "b2")
        #expect(drafts.draft(for: "b2").segments == [.text("看看 @")])
    }

    @Test("划词胶囊展开为原文后与相邻文字之间同样补分隔")
    func selectionExpansionIsSeparated() {
        let token = InlineToken(kind: .selection, title: "选区", symbol: "text.quote", detail: "Hello", attachmentKey: "selection")
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        guard case .dispatchUserMessage(_, let prompt, _, _, _, _) = ComposerDrafts.request(
            to: .bot(bot), segments: [.text("翻译"), .token(token), .text("成中文")], catalog: []
        ) else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(prompt == "翻译 Hello 成中文")
    }

    @Test("appendPlainText 在空草稿与已有胶囊/文本后追加内容并递增 revision")
    func appendPlainTextPreservesExistingSegments() {
        let drafts = ComposerDrafts()
        let initialRevision = drafts.draft(for: "b1").revision
        drafts.appendPlainText("第一段", for: "b1")
        #expect(drafts.draft(for: "b1").segments == [.text("第一段")])
        #expect(drafts.draft(for: "b1").revision == initialRevision + 1)

        drafts.appendPlainText("第二段", for: "b1")
        #expect(drafts.draft(for: "b1").segments == [.text("第一段\n第二段")])

        // 空文本不触发 revision 变更
        let revBeforeEmpty = drafts.draft(for: "b1").revision
        drafts.appendPlainText("", for: "b1")
        #expect(drafts.draft(for: "b1").revision == revBeforeEmpty)

        // 已有胶囊时保留胶囊并追加文本
        drafts.addAttachment(AttachmentItem(kind: .file, displayName: "doc.pdf", pathOrURL: "/tmp/doc.pdf"), for: "b2")
        drafts.appendPlainText("请查收", for: "b2")
        #expect(drafts.draft(for: "b2").segments.inlineTokens.count == 1)
        #expect(drafts.draft(for: "b2").segments.plainText.contains("请查收"))
    }

    @Test("ComposerAttributedTextCodec：富文本与 MessageSegment 往返一致并剔除孤立占位符")
    func attributedTextCodecRoundTripAndSanitization() {
        final class FakeAttachment {
            let token: InlineToken
            init(token: InlineToken) { self.token = token }
        }

        let quote = InlineToken(kind: .quote, title: "引用片段", symbol: "quote.bubble", detail: "全文")
        let bot = InlineToken(kind: .bot, title: "运维", symbol: "person", referenceName: "运维")
        let input: [MessageSegment] = [
            .text("你好 "),
            .token(quote),
            .token(bot),
            .text(" 帮我看看")
        ]

        let built = ComposerAttributedTextCodec.build(from: input, baseAttributes: [:]) { token, attrs in
            var tokenAttrs = attrs
            tokenAttrs[ComposerAttributedTextCodec.attachmentAttributeKey] = FakeAttachment(token: token)
            return NSAttributedString(string: "\u{FFFC}", attributes: tokenAttrs)
        }

        // 在末尾人为注入一个无附件属性的孤立 `\u{FFFC}`，验证提取时会被剔除
        let polluted = NSMutableAttributedString(attributedString: built)
        polluted.append(NSAttributedString(string: "\u{FFFC}结束"))

        let extracted = ComposerAttributedTextCodec.extractSegments(from: polluted) {
            ($0 as? FakeAttachment)?.token
        }
        #expect(extracted == [
            .text("你好 "),
            .token(quote),
            .token(bot),
            .text(" 帮我看看结束")
        ])
        #expect(extracted.plainText == "你好 @引用片段 @运维 帮我看看结束")
    }

    @Test("划词选区胶囊发送时，Agent 收到选中的原文（超长截断），气泡仍显示胶囊")
    func selectionTokenExpandsToSelectedTextInAgentPrompt() {
        let token = InlineToken(kind: .selection, title: "Feishu Selection (10 chars)", symbol: "text.quote", detail: "Hello Worl", attachmentKey: "selection")
        let segments: [MessageSegment] = [.text("翻译 "), .token(token)]
        let attachments = MessageAttachments(selectedText: "Hello World")
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")

        guard case .dispatchUserMessage(_, let prompt, let displayPrompt, let sent, _, _) = ComposerDrafts.request(to: .bot(bot), segments: segments, attachments: attachments, catalog: []) else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(prompt == "翻译 Hello World")
        #expect(displayPrompt == "翻译 @Feishu Selection (10 chars)")
        #expect(sent == segments)

        // 群聊同样展开；附件里没有原文时退回胶囊的 detail
        let group = BotGroup(id: "g", name: "群", memberIds: ["b1"])
        guard case .postGroupMessage(_, let groupPrompt, let groupSegments, _) = ComposerDrafts.request(to: .group(group), segments: segments, catalog: []) else {
            Issue.record("群聊应发 postGroupMessage")
            return
        }
        #expect(groupPrompt == "翻译 Hello Worl")
        #expect(groupSegments == segments)

        // 超过上限截断并加省略号，完整原文投递时放进 <selection>
        let long = String(repeating: "字", count: MessageAttachments.maxInlineSelectionLength + 10)
        guard case .dispatchUserMessage(_, let longPrompt, _, _, _, _) = ComposerDrafts.request(to: .bot(bot), segments: [.token(token)], attachments: MessageAttachments(selectedText: long), catalog: []) else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(longPrompt == String(long.prefix(MessageAttachments.maxInlineSelectionLength)) + "…")
    }

    @Test("立即发送标记随单聊请求下发；旧 JSON 缺该字段仍可解码")
    func sendNowTravelsWithRequestAndDecodesTolerantly() throws {
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        let request = ComposerDrafts.request(to: .bot(bot), segments: [.text("马上改")], catalog: [], sendNow: true)
        guard case .dispatchUserMessage(_, _, _, _, _, let sendNow) = request else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(sendNow == true)
        // 普通发送不带该标记
        guard case .dispatchUserMessage(_, _, _, _, _, let plain) = ComposerDrafts.request(to: .bot(bot), segments: [.text("慢慢改")], catalog: []) else {
            Issue.record("单聊应发 dispatchUserMessage")
            return
        }
        #expect(plain == nil)

        // 去掉 sendNow 模拟不带该可选字段的客户端 JSON：解码为 nil，按普通发送处理
        var object = try #require(try JSONSerialization.jsonObject(with: EngineProtocol.encode(request)) as? [String: Any])
        var payload = try #require(object["params"] as? [String: Any])
        payload.removeValue(forKey: "sendNow")
        object["params"] = payload
        let decoded = try EngineProtocol.decode(EngineRequest.self, from: JSONSerialization.data(withJSONObject: object))
        guard case .dispatchUserMessage(_, _, _, _, _, let oldSendNow) = decoded else {
            Issue.record("解码后应是 dispatchUserMessage")
            return
        }
        #expect(oldSendNow == nil)
    }
}

@MainActor
@Suite("语音识别结果接入草稿")
struct DictationDraftTests {
    @Test("识别文字追加到草稿末尾：中文直接相连、英文补空格、空白结果忽略，并递增 revision")
    func appendDictation() {
        let drafts = ComposerDrafts()
        drafts.appendDictation("  帮我看下 ", for: "a")
        #expect(drafts.draft(for: "a").segments == [.text("帮我看下")])
        let revision = drafts.draft(for: "a").revision
        drafts.appendDictation("日志", for: "a")
        #expect(drafts.draft(for: "a").segments == [.text("帮我看下日志")])
        #expect(drafts.draft(for: "a").revision > revision)

        drafts.setPlainText("deploy", for: "b")
        drafts.appendDictation("now", for: "b")
        #expect(drafts.draft(for: "b").segments == [.text("deploy now")])

        drafts.appendDictation("   ", for: "b")
        #expect(drafts.draft(for: "b").segments == [.text("deploy now")])
    }
}

@MainActor
@Suite("输入框草稿本地持久化")
struct DraftPersistenceTests {
    private func makeTempStore() -> (DraftStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-draft-tests-\(UUID().uuidString)", isDirectory: true)
        return (DraftStore(directory: dir), dir)
    }

    @Test("每个 Bot 草稿独立保存，重启后恢复，发送清空后从磁盘移除")
    func persistPerBotAndClear() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-test.sock")

        let first = ComposerDrafts(store: store, endpoint: endpoint)
        first.setPlainText("帮我查一下今天的日程", for: "bot-a")
        first.setPlainText("周报草稿", for: "bot-b")
        first.quoteMessage(taskId: "t1", text: "上一条回复", for: "bot-b")
        first.flushPersistence()

        // 模拟 App 重启或覆盖重装后的新实例
        let restarted = ComposerDrafts(store: store, endpoint: endpoint)
        #expect(restarted.draft(for: "bot-a").segments == [.text("帮我查一下今天的日程")])
        #expect(restarted.draft(for: "bot-a").revision == 1)
        #expect(restarted.draft(for: "bot-b").segments.plainText.contains("周报草稿"))
        #expect(restarted.attachments(for: "bot-b").quotedMessages.count == 1)
        #expect(restarted.draft(for: "bot-c").segments.isEmpty)

        // 清空 bot-a 应立即同步到磁盘，重启后不再出现
        restarted.clear(for: "bot-a", revision: restarted.draft(for: "bot-a").revision)
        let afterClear = ComposerDrafts(store: store, endpoint: endpoint)
        #expect(afterClear.draft(for: "bot-a").segments.isEmpty)
        #expect(afterClear.draft(for: "bot-b").segments.plainText.contains("周报草稿"))
    }

    @Test("恢复时自动剔除已失效的本地文件附件及其胶囊，保留文本与链接附件")
    func sanitizeMissingLocalAttachmentsOnRestore() {
        let (store, dir) = makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-test-sanitize.sock")

        let first = ComposerDrafts(store: store, endpoint: endpoint)
        first.setPlainText("看下这个", for: "bot-a")
        first.addAttachment(AttachmentItem(kind: .file, displayName: "gone.txt", pathOrURL: "/tmp/definitely-missing-\(UUID().uuidString).txt"), for: "bot-a")
        first.addAttachment(AttachmentItem(kind: .url, displayName: "官网", pathOrURL: "https://example.com"), for: "bot-a")
        first.flushPersistence()

        let restarted = ComposerDrafts(store: store, endpoint: endpoint)
        #expect(restarted.attachments(for: "bot-a").items.count == 1)
        #expect(restarted.attachments(for: "bot-a").items.first?.kind == .url)
        #expect(restarted.draft(for: "bot-a").segments.inlineTokens.count == 1)
        #expect(restarted.draft(for: "bot-a").segments.inlineTokens.first?.kind == .url)
        #expect(restarted.draft(for: "bot-a").segments.plainText.contains("看下这个"))
    }
}
