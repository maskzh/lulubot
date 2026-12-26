import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotDesign

@MainActor
@Suite("异步子代理内部唤醒：聊天流隐藏、保留正式回复与跨 Bot 协作隔离")
struct SubagentWakePillTests {
    private static func makePreparedItems(_ tasks: [DispatchTask]) -> [PreparedTranscriptItem] {
        TranscriptTimelineItem.build(for: tasks).map { item in
            PreparedTranscriptItem(
                timelineItem: item,
                markdownBlocks: [],
                attachments: [],
                imagePixelSizes: [:],
                reachableFilePaths: [],
                fileSubtitles: [:],
                userAttributedTexts: [:],
                isFullyPrepared: true
            )
        }
    }

    private static func rows(
        _ tasks: [DispatchTask],
        surfaces: [BotSurface] = []
    ) -> [TranscriptDisplayRow] {
        TranscriptRowBuilder.rows(makePreparedItems(tasks), surfaces: surfaces, showsReplyActions: false)
    }

    @Test("DispatchTask.isSubagentWake 仅匹配单聊中 senderBotId == 自身 botId 且非空的内部唤醒任务")
    func subagentWakeIdentification() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let wake = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。",
            fromBotId: nil,
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        #expect(wake.isSubagentWake == true)

        // 真正的跨 Bot 协作（回复与请求）绝不误判为子代理唤醒
        let crossBotReply = DispatchTask(
            id: "t-collab-reply",
            botId: "lumi",
            botName: "Lumi",
            prompt: "排查结论",
            fromBotId: nil,
            senderBotId: "coder", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        let crossBotRequest = DispatchTask(
            id: "t-collab-req",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮忙看下日志",
            fromBotId: "coder",
            senderBotId: "coder", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        // 即使 senderBotId 与 botId 相同，若带 fromBotId 也不按子代理唤醒处理
        let withFromBot = DispatchTask(
            id: "t-from-self",
            botId: "lumi",
            botName: "Lumi",
            prompt: "内部转交",
            fromBotId: "lumi",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        let emptyBotId = DispatchTask(
            id: "t-empty",
            botId: "",
            botName: "",
            prompt: "空标识",
            senderBotId: "", threadId: "",
            createdAt: base,
            status: .completed
        )
        let normalUser = DispatchTask(
            id: "t-user",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮我修个 bug", threadId: "lumi",
            createdAt: base,
            status: .completed
        )

        #expect(crossBotReply.isSubagentWake == false)
        #expect(crossBotRequest.isSubagentWake == false)
        #expect(withFromBot.isSubagentWake == false)
        #expect(emptyBotId.isSubagentWake == false)
        #expect(normalUser.isSubagentWake == false)
    }

    @Test("聊天流隐藏自发子代理唤醒提示行，保留父 Bot 的 post/reply/surfaces，跨 Bot 协作胶囊不受影响")
    func transcriptHidesSubagentWakeButKeepsReplyPostSurfacesAndBotPill() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let wakePrompt = "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。"
        var wakeTask = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: wakePrompt,
            fromBotId: nil,
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        wakeTask.postReplies = [TaskReply(text: "正在整理结论", createdAt: base.addingTimeInterval(2))]
        wakeTask.reply = TaskReply(text: "子代理已改好，测试全部通过。", createdAt: base.addingTimeInterval(5))

        // 仍在处理中的唤醒任务绑定了交互卡片：没有 user 行时卡片也必须保留
        let cardWakeTask = DispatchTask(
            id: "t-wake-card",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-2`（claude-code · cwd: /tmp/repo）进入阻塞等待处理。",
            fromBotId: nil,
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base.addingTimeInterval(10),
            status: .running
        )
        let card = BotSurface(
            id: "sf-wake-card",
            botId: "lumi",
            taskId: cardWakeTask.id,
            mode: .interactive,
            title: "确认卡片",
            components: [],
            createdAt: base.addingTimeInterval(11)
        )

        var collabReplyTask = DispatchTask(
            id: "t-collab",
            botId: "lumi",
            botName: "Lumi",
            prompt: "架构评审完成",
            fromBotId: nil,
            senderBotId: "architect", threadId: "lumi",
            createdAt: base.addingTimeInterval(20),
            status: .completed
        )
        collabReplyTask.reply = TaskReply(text: "收到，准备实施。", createdAt: base.addingTimeInterval(25))

        let collabReqTask = DispatchTask(
            id: "t-collab-req",
            botId: "lumi",
            botName: "Lumi",
            prompt: "请帮忙检查构建脚本",
            fromBotId: "architect",
            senderBotId: "architect", threadId: "lumi",
            createdAt: base.addingTimeInterval(40),
            status: .completed
        )

        let tasks = [wakeTask, cardWakeTask, collabReplyTask, collabReqTask]
        let items = Self.makePreparedItems(tasks)
        let rows = Self.rows(tasks, surfaces: [card])

        // 1. 子代理内部唤醒不再生成任何胶囊行
        #expect(rows.first { $0.id == "u-t-wake" } == nil)
        #expect(rows.first { $0.id == "u-t-wake-card" } == nil)

        // 2. 父 Bot 的 post、正式 reply 与绑定的卡片照常渲染
        #expect(rows.contains { $0.id == "p-t-wake-0-b0" })
        let wakeReplyRow = try #require(rows.first { $0.id == "r-t-wake-b0" })
        if case .replyMarkdown(_, let md) = wakeReplyRow.kind {
            #expect(md == "子代理已改好，测试全部通过。")
        } else {
            Issue.record("子代理唤醒后的父 Bot 回复应正常渲染")
        }
        #expect(rows.contains { $0.id == "surface-sf-wake-card" })

        // 3. 跨 Bot 协作回复与请求 100% 保持原 .botPill 行为
        let collabReplyRow = try #require(rows.first { $0.id == "u-t-collab" })
        #expect(collabReplyRow.kind == .botPill(senderBotId: "architect", isReply: true, text: "架构评审完成"))
        let collabReqRow = try #require(rows.first { $0.id == "u-t-collab-req" })
        #expect(collabReqRow.kind == .botPill(senderBotId: "architect", isReply: false, text: "请帮忙检查构建脚本"))

        // 4. 隐藏提示词不进入可引用用户消息集合
        let quotes = TranscriptRowBuilder.quoteSources(items)
        #expect(quotes["u-t-wake"] == nil)
        #expect(quotes["u-t-wake-card"] == nil)
        #expect(quotes["u-t-collab"] == nil)
        #expect(quotes["r-t-wake"] != nil)
    }

    @Test("隐藏唤醒行后时间分隔线只按可见行计算，不产生孤立或多余的分隔线")
    func hiddenWakeDoesNotCreateOrphanTimeSeparator() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var normalTask = DispatchTask(
            id: "t-normal",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮我查下日志", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        normalTask.reply = TaskReply(text: "查到了", createdAt: base.addingTimeInterval(5))

        // 1. 与上一条可见消息只隔 1 分钟：隐藏唤醒行后不应在回复前多出分隔线
        var nearWake = DispatchTask(
            id: "t-wake-near",
            botId: "lumi",
            botName: "Lumi",
            prompt: "协作板有 2 条新进展，请结合上方 <board> 记录继续处理。",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base.addingTimeInterval(60),
            status: .completed
        )
        nearWake.reply = TaskReply(text: "近处父 Bot 回复", createdAt: base.addingTimeInterval(65))

        // 2. 与上一条可见消息隔超过 30 分钟：分隔线应落在这条可见回复上
        var farWake = DispatchTask(
            id: "t-wake-far",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-far`（codex · cwd: /tmp/repo）已退出（exit=1）。",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base.addingTimeInterval(4000),
            status: .completed
        )
        farWake.reply = TaskReply(text: "远处父 Bot 回复", createdAt: base.addingTimeInterval(4010))

        let rows = Self.rows([normalTask, nearWake, farWake])
        let separatorIds = rows.compactMap { row -> String? in
            if case .timeSeparator = row.kind { return row.id }
            return nil
        }
        #expect(separatorIds == ["sep-u-t-normal", "sep-r-t-wake-far"])
        #expect(!rows.contains { $0.id.hasPrefix("sep-u-t-wake") })
    }

    @Test("子代理唤醒回复被其他任务插队时，隐藏提示行不再生成引用标签")
    func interleavedWakeReplyHasNoQuoteLabel() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var wakeTask = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-9`（codex · cwd: /tmp/repo）已完成本轮工作。",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        wakeTask.reply = TaskReply(text: "验收完成", createdAt: base.addingTimeInterval(30))

        var inserted = DispatchTask(
            id: "t-user",
            botId: "lumi",
            botName: "Lumi",
            prompt: "顺便看下进度", threadId: "lumi",
            createdAt: base.addingTimeInterval(10),
            status: .completed
        )
        inserted.reply = TaskReply(text: "马上就好", createdAt: base.addingTimeInterval(15))

        let items = TranscriptTimelineItem.build(for: [wakeTask, inserted])
        if case .reply(let task, _, let quote, _) = items.last?.entry {
            #expect(task.id == wakeTask.id)
            #expect(quote == nil)
        } else {
            Issue.record("预期最后一条为父 Bot 回复")
        }
        let rows = Self.rows([wakeTask, inserted])
        #expect(rows.first { $0.id == "r-t-wake-hdr" } == nil)
        #expect(rows.contains { $0.id == "r-t-wake-b0" })
    }

    @Test("会话列表预览跳过内部唤醒提示词，优先展示父 Bot 正式回复")
    func conversationPreviewSkipsSubagentWakePrompt() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var normalTask = DispatchTask(
            id: "t-normal",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮我修个 bug", threadId: "lumi",
            createdAt: base,
            status: .completed
        )
        normalTask.reply = TaskReply(text: "已经修好了", createdAt: base.addingTimeInterval(5))

        // 唤醒任务没有回复时跳过内部提示词，回退到上一条可见消息的回复
        let pendingWake = DispatchTask(
            id: "t-wake-pending",
            botId: "lumi",
            botName: "Lumi",
            prompt: "协作板有 2 条新进展，请结合上方 <board> 记录继续处理。",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base.addingTimeInterval(60),
            status: .running
        )
        #expect(ConversationPreview.text(for: [normalTask, pendingWake], fallback: "简介") == "已经修好了")

        // 唤醒任务已有父 Bot 正式回复时正常展示回复
        var repliedWake = pendingWake
        repliedWake.status = .completed
        repliedWake.reply = TaskReply(text: "子代理汇报已处理完成", createdAt: base.addingTimeInterval(70))
        #expect(ConversationPreview.text(for: [normalTask, repliedWake], fallback: "简介") == "子代理汇报已处理完成")

        // 只有 post 过程说明时沿用原逻辑展示最后一条 post
        var postedWake = pendingWake
        postedWake.postReplies = [TaskReply(text: "正在继续处理中", createdAt: base.addingTimeInterval(65))]
        #expect(ConversationPreview.text(for: [normalTask, postedWake], fallback: "简介") == "正在继续处理中")

        // 仅有一条尚未回复的唤醒任务时回退到 Bot 简介，不暴露内部提示词
        #expect(ConversationPreview.text(for: [pendingWake], fallback: "简介") == "简介")

        // 普通用户任务仍展示用户提问，跨 Bot 协作胶囊文本仍正常展示
        let plainUser = DispatchTask(
            id: "t-user",
            botId: "lumi",
            botName: "Lumi",
            prompt: "请帮忙看下发布单", threadId: "lumi",
            createdAt: base.addingTimeInterval(80),
            status: .running
        )
        let crossBot = DispatchTask(
            id: "t-collab",
            botId: "lumi",
            botName: "Lumi",
            prompt: "架构评审完成",
            senderBotId: "architect", threadId: "lumi",
            createdAt: base.addingTimeInterval(90),
            status: .running
        )
        #expect(ConversationPreview.text(for: [plainUser], fallback: "简介") == "请帮忙看下发布单")
        #expect(ConversationPreview.text(for: [crossBot], fallback: "简介") == "架构评审完成")
    }

    @Test("子代理内部唤醒任务不产生未读事件")
    func subagentWakeDoesNotProduceUnread() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let wakeTask = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。",
            senderBotId: "lumi", threadId: "lumi",
            createdAt: base,
            status: .completed,
            reply: TaskReply(text: "父 Bot 回复", createdAt: base.addingTimeInterval(5))
        )
        let events = UnreadCalculator.events(for: "lumi", tasks: [wakeTask], surfaces: [])
        #expect(events.isEmpty)
    }
}
