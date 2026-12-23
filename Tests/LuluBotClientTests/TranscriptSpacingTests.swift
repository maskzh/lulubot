import Foundation
import Observation
import Testing
@testable import LuluBotCore
@testable import LuluBotDesign
import LuluBotClient
import LuluBotKit

@MainActor
@Suite("对话行模型：引用原文、系统消息、思考态与卡片滚动归属")
struct TranscriptSpacingTests {
    private func completedTask(_ id: String, group: String? = nil, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: "a", botName: "A", prompt: "问题 \(id)", groupId: group, createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = .completed
        task.reply = TaskReply(text: "回复 \(id)", createdAt: Date(timeIntervalSince1970: seconds + 1))
        return task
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
                createdAt: Date(timeIntervalSince1970: 0.5)
            )
        ]
        let emptyUser = DispatchTask(
            id: "empty-u", botId: "a", botName: "A", prompt: "   ", createdAt: Date(timeIntervalSince1970: 5), status: .completed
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
            displayPrompt: "大家看下方案", groupId: "g1",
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
            displayPrompt: "卡片操作：发布单 · deploy", createdAt: Date(timeIntervalSince1970: 20), isSystemEvent: true
        )
        callback.status = .completed
        callback.reply = TaskReply(text: "已处理", createdAt: Date(timeIntervalSince1970: 21))
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [completedTask("t1", at: 0), callback])
        #expect(!model.displayRows.contains { $0.id == "u-cb" })
        #expect(model.displayRows.contains { $0.kind.replyId == "r-cb" })
    }

    @Test("已写入回复但仍处于运行中的任务保持思考态，不提前隐藏 loading")
    func repliedRunningTaskRemainsThinking() {
        var task = completedTask("t1", at: 0)
        task.status = .running
        let model = BotConversationModel(botId: "a", fileExists: { _ in true })
        model.update(tasks: [task])
        #expect(model.pendingStartDate == task.createdAt)
        #expect(model.pendingCount == 1)
    }

    @Test("任务已 reply 结单但 Agent 运行态仍为 working 时，思考态保持非空，回到 idle 时触发观测并清零，且不受其他 Bot 状态变更干扰")
    func workingStatusKeepsThinkingVisibleAfterReplyAndNotifiesOnIdle() {
        final class FlagBox: @unchecked Sendable {
            var triggered = false
        }

        let mirror = EngineMirror()
        let botA = Bot(
            id: "a", name: "Lumi", agentId: "agy",
            workspacePath: "/tmp/a", herdrSessionName: "bot-a", memoryNamespace: "bot-a"
        )
        let botB = Bot(
            id: "b", name: "Coder", agentId: "codex",
            workspacePath: "/tmp/b", herdrSessionName: "bot-b", memoryNamespace: "bot-b"
        )
        let models = ConversationModels(
            mirror: mirror,
            remoteFiles: RemoteFiles(),
            chatFontSize: .medium,
            showsReplyActions: true
        )
        func dispatch(_ event: EngineEvent) {
            if mirror.apply(event) { models.apply(event) }
        }

        let since = Date(timeIntervalSince1970: 100)
        dispatch(.bots([botA, botB]))
        let modelA = models.model(for: botA.id)

        // 任务已 reply 结单，但 Agent 仍在收尾（working）
        let replied = completedTask("t1", at: 90)
        dispatch(.tasks([replied]))
        dispatch(.botStatuses([botA.id: BotRuntimeStatus(state: .working, statusSince: since)]))
        #expect(modelA.pendingStartDate == nil)
        #expect(modelA.thinkingStartDate == since)

        // 其他 Bot 状态变化不触发当前 Bot 的 thinkingStartDate 观测
        let unrelated = FlagBox()
        withObservationTracking {
            _ = modelA.thinkingStartDate
        } onChange: {
            unrelated.triggered = true
        }
        dispatch(.botStatuses([
            botA.id: BotRuntimeStatus(state: .working, statusSince: since),
            botB.id: BotRuntimeStatus(state: .working, statusSince: since)
        ]))
        #expect(!unrelated.triggered)

        // 当前 Bot 从 working 回到 idle，必须触发观测并清零 thinkingStartDate
        let idle = FlagBox()
        withObservationTracking {
            _ = modelA.thinkingStartDate
        } onChange: {
            idle.triggered = true
        }
        dispatch(.botStatuses([
            botA.id: BotRuntimeStatus(state: .idle),
            botB.id: BotRuntimeStatus(state: .working, statusSince: since)
        ]))
        #expect(idle.triggered)
        #expect(modelA.thinkingStartDate == nil)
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

    @Test("单图附件缺失预测量头信息时按已解码图片像素尺寸自适应收敛，竖图边框紧贴原图比例不撑满 4:3")
    func singleAttachmentFallsBackToLoadedImagePixelSize() {
        // 模拟 2:3 竖图降采样至 640px 后的像素尺寸（如 iOS 远程图或未命中文件头缓存时）
        let portrait = ImageAttachmentGrid.resolvedSingleDisplaySize(
            premeasuredPixelSize: nil,
            cachedPixelSize: nil,
            loadedImagePixelSize: CGSize(width: 427, height: 640),
            maxWidth: 280,
            maxHeight: 210
        )
        #expect(portrait == CGSize(width: 140, height: 210))

        // 3:2 横图按最大宽度等比收敛
        let landscape = ImageAttachmentGrid.resolvedSingleDisplaySize(
            premeasuredPixelSize: nil,
            cachedPixelSize: nil,
            loadedImagePixelSize: CGSize(width: 640, height: 427),
            maxWidth: 280,
            maxHeight: 210
        )
        #expect(landscape == CGSize(width: 280, height: 187))
    }
}

@MainActor
@Suite("回复正文占位行与预编译后的正文行身份一致")
struct TranscriptPlaceholderRowTests {
    @Test("冷缓存的纯文本占位行与第一块同 ID：回填后原地更新，不整批换行导致滚动位置错乱")
    func placeholderKeepsFirstBlockId() throws {
        var task = DispatchTask(
            id: "t1", botId: "a", botName: "A", prompt: "问题", createdAt: Date(timeIntervalSince1970: 0)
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
        // 纯文字回复整段一行，预编译前后同一行
        #expect(placeholder.count == 1)
        #expect(prepared == placeholder)
    }

    @Test("独占一段的图片单独成行（沿用内联图片视图），前后文字各一行 Markdown，首行 ID 与占位行一致")
    func standaloneImageSplitsReplyRows() throws {
        var task = DispatchTask(
            id: "t2", botId: "a", botName: "A", prompt: "问题", createdAt: Date(timeIntervalSince1970: 0)
        )
        task.status = .completed
        let text = "看图\n\n![截图](/tmp/shot.png)\n\n结论"
        task.reply = TaskReply(text: text, createdAt: Date(timeIntervalSince1970: 1))
        let timeline = TranscriptTimelineItem.build(for: [task])
        let reply = try #require(timeline.first { $0.entry.isReply })
        let items = timeline.map { item in
            PreparedTranscriptItem(
                timelineItem: item, markdownBlocks: item.id == reply.id ? MarkdownCache.blocks(for: text) : [], attachments: [],
                imagePixelSizes: [:], reachableFilePaths: [], fileSubtitles: [:], userAttributedTexts: [:], isFullyPrepared: true
            )
        }
        let rows = TranscriptRowBuilder.rows(items, surfaces: [], showsReplyActions: false).filter { $0.kind.replyId == reply.id }
        #expect(rows.count == 3)
        #expect(rows[0].id == "\(reply.id)-b0")
        guard case .replyMarkdown(_, let first) = rows[0].kind,
              case .replyBlock(_, .image(let alt, let url), _) = rows[1].kind,
              case .replyMarkdown(_, let last) = rows[2].kind else {
            Issue.record("结构不符：\(rows.map(\.kind))")
            return
        }
        #expect(first == "看图")
        #expect(alt == "截图")
        #expect(url == URL(fileURLWithPath: "/tmp/shot.png"))
        #expect(last == "结论")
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

    @Test("预热后第一次进入拿到的就是已在后台预编译的同一个模型，回复已是正式正文行")
    func prewarmPreparesBeforeFirstOpen() async throws {
        let mirror = EngineMirror()
        mirror.apply(.bots([Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")]))
        var task = DispatchTask(id: "w1", botId: "a", botName: "A", prompt: "问题", groupId: nil, createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        // 每次用不同正文，避开全局 Markdown 缓存
        task.reply = TaskReply(text: "预热测试 \(UUID().uuidString)\n\n第二段", createdAt: Date(timeIntervalSince1970: 2))
        mirror.apply(.tasks([task]))
        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .medium, showsReplyActions: false)
        models.prewarm(["a"])
        try await waitUntil {
            models.model(for: "a").displayRows.contains { if case .replyMarkdown = $0.kind { true } else { false } }
        }
        let rows = models.model(for: "a").displayRows.filter { $0.kind.replyId != nil }
        // 回复正文整段交给原生 Markdown 视图，只占一行
        #expect(rows.count == 1)
        #expect(rows.allSatisfy { if case .replyMarkdown = $0.kind { true } else { false } })
    }

    @Test("收到会话或任务事件后自动预热（Mac 与 iOS 共用，无需各端单独触发）")
    func applyEventAutoPrewarmsConversations() async throws {
        let mirror = EngineMirror()
        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .medium, showsReplyActions: true)
        let bots = [Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")]
        mirror.apply(.bots(bots))
        models.apply(.bots(bots))
        var task = DispatchTask(id: "w2", botId: "b", botName: "B", prompt: "问题", groupId: nil, createdAt: Date(timeIntervalSince1970: 1))
        task.status = .completed
        task.reply = TaskReply(text: "自动预热 \(UUID().uuidString)\n\n第二段", createdAt: Date(timeIntervalSince1970: 2))
        mirror.apply(.tasks([task]))
        models.apply(.tasks([task]))
        try await waitUntil {
            models.model(for: "b").displayRows.contains {
                if case .replyMarkdown = $0.kind { true } else { false }
            }
        }
        let bodyRows = models.model(for: "b").displayRows.filter {
            if case .replyMarkdown = $0.kind { true } else { false }
        }
        #expect(bodyRows.count == 1)
    }
}
