import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotDesign
import LuluBotClient

@MainActor
@Suite("对话留白：回复操作栏占位只在显示它的平台生效")
struct TranscriptSpacingTests {
    private func completedTask(_ id: String, group: String? = nil, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: "a", botName: "A", prompt: "问题 \(id)", groupId: group,
            inboxDirPath: "/tmp/\(id)", createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = .completed
        task.reply = TaskReply(text: "回复 \(id)", createdAt: Date(timeIntervalSince1970: seconds + 1))
        return task
    }

    private func rows(showsReplyActions: Bool) -> [TranscriptDisplayRow] {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: showsReplyActions)
        model.update(tasks: [completedTask("t1", at: 0), completedTask("t2", at: 10)])
        return model.displayRows
    }

    @Test("不显示操作栏时不生成操作栏行，回复最后一行直接留任务间隔")
    func menuStyleHasNoActionRows() throws {
        let result = rows(showsReplyActions: false)
        #expect(!result.contains { if case .replyActions = $0.kind { true } else { false } })
        // 第二条用户消息之前的一行，就是上一条回复的最后一行
        let secondUserIndex = try #require(result.lastIndex { if case .userMessage = $0.kind { true } else { false } })
        let previous = result[result[..<secondUserIndex].lastIndex { if case .timeSeparator = $0.kind { false } else { true } }!]
        #expect(previous.kind.replyId != nil)
        #expect(previous.bottomPadding == DS.Spacing.section)
    }

    @Test("显示操作栏时正文与操作栏之间留小间距，操作栏后留任务间隔")
    func inlineStyleKeepsActionRows() throws {
        let result = rows(showsReplyActions: true)
        let actionIndex = try #require(result.lastIndex { if case .replyActions = $0.kind { true } else { false } })
        #expect(result[actionIndex - 1].bottomPadding == DS.Spacing.md)
    }

    @Test("Bot 回复、用户主消息、单聊追发与群聊用户发言均可按 quoteGroupId 查到可引用原文")
    func quoteSourcesIncludeUserMessagesFollowUpsGroupPostsAndReplies() throws {
        var single = completedTask("t1", at: 0)
        single.segments = [
            .token(InlineToken(kind: .file, title: "spec.md", symbol: "doc")),
            .text(" 请审查")
        ]
        single.followUps = [
            TaskFollowUp(
                id: "fu1",
                prompt: "补充一点",
                displayPrompt: "补充一点",
                segments: [.text("补充一点")],
                inboxDirPath: "/tmp/fu1",
                createdAt: Date(timeIntervalSince1970: 0.5)
            )
        ]
        let emptyUser = DispatchTask(
            id: "empty-u", botId: "a", botName: "A", prompt: "   ",
            inboxDirPath: "/tmp/empty", createdAt: Date(timeIntervalSince1970: 5), status: .completed
        )
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [single, emptyUser])

        #expect(model.quoteSources["r-t1"]?.text == "回复 t1")
        #expect(model.quoteSources["r-t1"]?.source == .reply)
        #expect(model.quoteSources["u-t1"]?.text == "@spec.md 请审查")
        #expect(model.quoteSources["u-t1"]?.source == .user)
        #expect(model.quoteSources["u-t1"]?.followUpId == nil)
        #expect(model.quoteSources["f-fu1"]?.text == "补充一点")
        #expect(model.quoteSources["f-fu1"]?.source == .user)
        #expect(model.quoteSources["f-fu1"]?.followUpId == "fu1")
        #expect(model.quoteSources["u-empty-u"] == nil)

        let userRow = try #require(model.displayRows.first { $0.id == "u-t1" })
        let followUpRow = try #require(model.displayRows.first { $0.id == "f-fu1" })
        #expect(userRow.quoteGroupId == "u-t1")
        #expect(followUpRow.quoteGroupId == "f-fu1")

        // 群聊用户发言同样收录为可引用用户消息
        let groupPost = DispatchTask(
            id: "gp1", botId: "g1", botName: "产品群", prompt: "大家看下方案",
            displayPrompt: "大家看下方案", groupId: "g1", inboxDirPath: "/tmp/gp1",
            createdAt: Date(timeIntervalSince1970: 10), status: .completed
        )
        let groupModel = BotConversationModel(botId: "g1", fileExists: { _ in true }, showsReplyActions: false)
        groupModel.update(tasks: [groupPost])
        #expect(groupModel.quoteSources["u-gp1"]?.text == "大家看下方案")
        #expect(groupModel.quoteSources["u-gp1"]?.source == .user)
    }

    @Test("卡片回调（系统事件）不在对话流里显示成系统消息，交互反馈由卡片自身给出")
    func surfaceCallbackHasNoSystemRow() {
        var callback = DispatchTask(
            id: "cb", botId: "a", botName: "A", prompt: "\(DispatchTask.surfaceCallbackPromptPrefix)surface_id=s1] …",
            displayPrompt: "卡片操作：发布单 · deploy", inboxDirPath: "/tmp/cb", createdAt: Date(timeIntervalSince1970: 20), isSystemEvent: true
        )
        callback.status = .completed
        callback.reply = TaskReply(text: "已处理", createdAt: Date(timeIntervalSince1970: 21))
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [completedTask("t1", at: 0), callback])
        #expect(!model.displayRows.contains { $0.id == "u-cb" })
        #expect(model.displayRows.contains { $0.kind.replyId == "r-cb" })
    }

    @Test("已写入回复、只等本轮收尾的任务不再显示思考态")
    func repliedRunningTaskIsNotThinking() {
        var task = completedTask("t1", at: 0)
        task.status = .running
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [task])
        #expect(model.pendingStartDate == nil)
        #expect(model.pendingCount == 0)
    }

    @Test("挂在回复下的卡片算作该回复的一部分，收到回复时一起参与滚动定位")
    func replyCardFollowsReplyScroll() {
        var task = completedTask("t1", at: 0)
        task.reply?.surfaceIds = ["s1"]
        let card = BotSurface(id: "s1", botId: "a", taskId: "t1", mode: .interactive, status: .active, title: "卡片", components: [])
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [task])
        model.update(surfaces: [card])
        let cardRow = model.displayRows.first { $0.id == "surface-s1" }
        #expect(cardRow?.scrollReplyId == "r-t1")
        #expect(cardRow?.kind.replyId == nil)
    }
}

@MainActor
@Suite("回复正文占位行与预编译后的块行身份一致")
struct TranscriptPlaceholderRowTests {
    @Test("冷缓存的纯文本占位行与第一块同 ID：回填后原地更新，不整批换行导致滚动位置错乱")
    func placeholderKeepsFirstBlockId() throws {
        var task = DispatchTask(
            id: "t1", botId: "a", botName: "A", prompt: "问题",
            inboxDirPath: "/tmp/t1", createdAt: Date(timeIntervalSince1970: 0)
        )
        task.status = .completed
        let text = "第一段\n\n第二段"
        task.reply = TaskReply(text: text, createdAt: Date(timeIntervalSince1970: 1))
        let timeline = TranscriptTimelineItem.build(for: [task])
        let reply = try #require(timeline.first { $0.entry.isReply })
        func replyRowIds(blocks: [MarkdownBlock]) -> [String] {
            let items = timeline.map { item in
                PreparedTranscriptItem(
                    timelineItem: item, markdownBlocks: item.id == reply.id ? blocks : [], attachments: [],
                    imagePixelSizes: [:], reachableFilePaths: [], fileSubtitles: [:], userAttributedTexts: [:], isFullyPrepared: true
                )
            }
            return TranscriptRowBuilder.rows(items, surfaces: [], showsReplyActions: false)
                .filter { $0.kind.replyId == reply.id }.map(\.id)
        }
        let placeholder = replyRowIds(blocks: [])
        let prepared = replyRowIds(blocks: MarkdownCache.blocks(for: text))
        #expect(placeholder.count == 1)
        #expect(prepared.count == 2)
        #expect(prepared.first == placeholder.first)
    }
}


@MainActor
@Suite("会话内容提前预编译")
struct ConversationPrewarmTests {
    /// 后台预编译完成等待上限（避免全量并发测试占满主线程时固定 sleep 偶发超时）
    private static let prewarmWaitLimit: Duration = .seconds(2)
    /// 轮询间隔
    private static let prewarmPollInterval: Duration = .milliseconds(20)

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + Self.prewarmWaitLimit
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: Self.prewarmPollInterval)
        }
    }

    @Test("预热后第一次进入拿到的就是已在后台预编译的同一个模型，回复已是正式块行")
    func prewarmPreparesBeforeFirstOpen() async throws {
        let mirror = EngineMirror()
        mirror.apply(.bots([Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")]))
        var task = DispatchTask(id: "w1", botId: "a", botName: "A", prompt: "问题", groupId: nil, inboxDirPath: "/tmp/w1", createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        // 每次用不同正文，避开全局 Markdown 缓存
        task.reply = TaskReply(text: "预热测试 \(UUID().uuidString)\n\n第二段", createdAt: Date(timeIntervalSince1970: 2))
        mirror.apply(.tasks([task]))
        let models = ConversationModels(mirror: mirror, chatFontSize: .medium, showsReplyActions: false)
        models.prewarm(["a"])
        try await waitUntil {
            models.model(for: "a").displayRows.filter { $0.kind.replyId != nil }.count == 2
        }
        let rows = models.model(for: "a").displayRows.filter { $0.kind.replyId != nil }
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { if case .replyBlock = $0.kind { true } else { false } })
    }

    @Test("收到会话或任务事件后自动预热（Mac 与 iOS 共用，无需各端单独触发）")
    func applyEventAutoPrewarmsConversations() async throws {
        let mirror = EngineMirror()
        let models = ConversationModels(mirror: mirror, chatFontSize: .medium, showsReplyActions: true)
        let bots = [Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")]
        mirror.apply(.bots(bots))
        models.apply(.bots(bots))
        var task = DispatchTask(id: "w2", botId: "b", botName: "B", prompt: "问题", groupId: nil, inboxDirPath: "/tmp/w2", createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        task.reply = TaskReply(text: "自动预热 \(UUID().uuidString)\n\n第二段", createdAt: Date(timeIntervalSince1970: 2))
        mirror.apply(.tasks([task]))
        models.apply(.tasks([task]))
        try await waitUntil {
            models.model(for: "b").displayRows.filter {
                if case .replyBlock = $0.kind { true } else { false }
            }.count == 2
        }
        let blockRows = models.model(for: "b").displayRows.filter {
            if case .replyBlock = $0.kind { true } else { false }
        }
        #expect(blockRows.count == 2)
    }
}
