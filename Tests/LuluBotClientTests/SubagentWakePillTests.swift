import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotDesign

@MainActor
@Suite("异步子代理唤醒胶囊：独立识别、展示文案与跨 Bot 协作隔离")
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

    @Test("DispatchTask.isSubagentWake 仅匹配单聊中 senderBotId == botId 且 fromBotId == nil 的唤醒任务")
    func subagentWakeIdentification() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let wake = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。",
            fromBotId: nil,
            senderBotId: "lumi",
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
            senderBotId: "coder",
            createdAt: base,
            status: .completed
        )
        let crossBotRequest = DispatchTask(
            id: "t-collab-req",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮忙看下日志",
            fromBotId: "coder",
            senderBotId: "coder",
            createdAt: base,
            status: .completed
        )
        // 即使 senderBotId 与 botId 相同，若带 fromBotId 或处于群聊也不按单聊子代理唤醒处理
        let withFromBot = DispatchTask(
            id: "t-from-self",
            botId: "lumi",
            botName: "Lumi",
            prompt: "内部转交",
            fromBotId: "lumi",
            senderBotId: "lumi",
            createdAt: base,
            status: .completed
        )
        let inGroup = DispatchTask(
            id: "t-group",
            botId: "lumi",
            botName: "Lumi",
            prompt: "群消息",
            senderBotId: "lumi",
            groupId: "grp-1",
            createdAt: base,
            status: .completed
        )
        let normalUser = DispatchTask(
            id: "t-user",
            botId: "lumi",
            botName: "Lumi",
            prompt: "帮我修个 bug",
            createdAt: base,
            status: .completed
        )

        #expect(crossBotReply.isSubagentWake == false)
        #expect(crossBotRequest.isSubagentWake == false)
        #expect(withFromBot.isSubagentWake == false)
        #expect(inGroup.isSubagentWake == false)
        #expect(normalUser.isSubagentWake == false)
    }

    @Test("SubagentWakePresentation 解析标准汇报首行、终端图标、中英文案与异常括号 cwd")
    func subagentWakePresentationParsing() {
        // 图标与项目现有子代理工具组、终端入口完全一致
        #expect(SubagentWakePresentation.symbolName == BotToolGroup.subagents.systemImage)
        #expect(SubagentWakePresentation.symbolName == SessionTerminalEntry.symbolName)
        #expect(SubagentWakePresentation.symbolName == "terminal")

        // 1. 标准完成汇报（含多行输出摘要与操作提示）
        let completedText = """
        异步编码子代理 `fix-pill-01`（codex · cwd: /Users/zyc/repo）已完成本轮工作。

        最近输出摘要：
        ```
        all tests passed
        ```

        如需继续追问请调用 `subagent_send`。
        """
        let zh = SubagentWakePresentation.parse(completedText, language: .zhHans)
        #expect(zh.subagentName == "fix-pill-01")
        #expect(zh.pillLabel == "子代理")
        #expect(zh.pillSummary == "fix-pill-01 · 已完成本轮工作")
        #expect(zh.detailTitle == "子代理汇报")
        #expect(zh.detailSubtitle == "fix-pill-01")
        #expect(zh.inlinePreview == "子代理：fix-pill-01 · 已完成本轮工作")

        let en = SubagentWakePresentation.parse(completedText, language: .en)
        #expect(en.pillLabel == "Subagent")
        #expect(en.detailTitle == "Subagent Report")
        #expect(en.detailSubtitle == "fix-pill-01")
        #expect(en.inlinePreview == "Subagent: fix-pill-01 · 已完成本轮工作")

        // 2. 异常退出 + cwd 中包含半角括号，不误截断括号
        let exitText = "异步编码子代理 `sub-worker`（claude-code · cwd: /Users/zyc/My (Project)）异常退出（exit=1）。"
        let exited = SubagentWakePresentation.parse(exitText, language: .zhHans)
        #expect(exited.subagentName == "sub-worker")
        #expect(exited.pillSummary == "sub-worker · 异常退出（exit=1）")

        // 3. 阻塞等待汇报
        let blockedText = """
        异步编码子代理 `sub-blk`（claude-code · cwd: /tmp/w）进入阻塞等待处理。
        阻塞原因（approval）：需要确认执行命令
        """
        let blocked = SubagentWakePresentation.parse(blockedText, language: .zhHans)
        #expect(blocked.subagentName == "sub-blk")
        #expect(blocked.pillSummary == "sub-blk · 进入阻塞等待处理")

        // 4. 忙时合并唤醒或非标准多行文案回退：取首个非空行并清理反引号
        let mergedText = "协作板有 2 条新进展，请结合上方 <board> 记录继续处理。\n第二行忽略"
        let merged = SubagentWakePresentation.parse(mergedText, language: .zhHans)
        #expect(merged.subagentName == nil)
        #expect(merged.detailTitle == "子代理汇报")
        #expect(merged.detailSubtitle == nil)
        #expect(merged.pillSummary == "协作板有 2 条新进展，请结合上方 <board> 记录继续处理。")

        // 5. 空文案回退到标题，不出现悬空冒号
        let empty = SubagentWakePresentation.parse("   \n  ", language: .zhHans)
        #expect(empty.pillSummary.isEmpty)
        #expect(empty.inlinePreview == "子代理汇报")
    }

    @Test("聊天流对自发子代理唤醒生成 subagentPill，保留父 Bot 回复，且跨 Bot 协作保持 botPill 不变")
    func transcriptRowsSeparateSubagentPillFromBotCollaborationPill() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let wakePrompt = "异步编码子代理 `sub-1`（codex · cwd: /tmp/repo）已完成本轮工作。"
        var wakeTask = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: wakePrompt,
            fromBotId: nil,
            senderBotId: "lumi",
            createdAt: base,
            status: .completed
        )
        wakeTask.reply = TaskReply(text: "子代理已改好，测试全部通过。", createdAt: base.addingTimeInterval(5))

        var collabReplyTask = DispatchTask(
            id: "t-collab",
            botId: "lumi",
            botName: "Lumi",
            prompt: "架构评审完成",
            fromBotId: nil,
            senderBotId: "architect",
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
            senderBotId: "architect",
            createdAt: base.addingTimeInterval(40),
            status: .completed
        )

        let items = Self.makePreparedItems([wakeTask, collabReplyTask, collabReqTask])
        let rows = TranscriptRowBuilder.rows(items, surfaces: [], showsReplyActions: false)

        // 1. 子代理唤醒生成独立 .subagentPill，而非 .botPill，且父 Bot 回复照常渲染
        let wakeRow = try #require(rows.first { $0.id == "u-t-wake" })
        #expect(wakeRow.kind == .subagentPill(text: wakePrompt))
        let wakeReplyRow = try #require(rows.first { $0.id == "r-t-wake-b0" })
        if case .replyMarkdown(_, let md) = wakeReplyRow.kind {
            #expect(md == "子代理已改好，测试全部通过。")
        } else {
            Issue.record("子代理唤醒后的父 Bot 回复应正常渲染")
        }

        // 2. 跨 Bot 协作回复与请求 100% 保持原 .botPill 行为
        let collabReplyRow = try #require(rows.first { $0.id == "u-t-collab" })
        #expect(collabReplyRow.kind == .botPill(senderBotId: "architect", isReply: true, text: "架构评审完成"))

        let collabReqRow = try #require(rows.first { $0.id == "u-t-collab-req" })
        #expect(collabReqRow.kind == .botPill(senderBotId: "architect", isReply: false, text: "请帮忙检查构建脚本"))

        // 3. 子代理胶囊与跨 Bot 胶囊均不进入可引用用户消息集合
        let quotes = TranscriptRowBuilder.quoteSources(items)
        #expect(quotes["u-t-wake"] == nil)
        #expect(quotes["u-t-collab"] == nil)
        #expect(quotes["r-t-wake"] != nil)
    }

    @Test("子代理唤醒任务被其他任务插队时，回复引用标签使用清爽的子代理摘要而非原始提示词")
    func crossTaskQuoteUsesCleanSubagentSummary() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var wakeTask = DispatchTask(
            id: "t-wake",
            botId: "lumi",
            botName: "Lumi",
            prompt: "异步编码子代理 `sub-9`（codex · cwd: /Users/zyc/very/long/path）已完成本轮工作。",
            fromBotId: nil,
            senderBotId: "lumi",
            createdAt: base,
            status: .completed
        )
        wakeTask.reply = TaskReply(text: "验收完成", createdAt: base.addingTimeInterval(30))

        var inserted = DispatchTask(
            id: "t-user",
            botId: "lumi",
            botName: "Lumi",
            prompt: "顺便看下进度",
            createdAt: base.addingTimeInterval(10),
            status: .completed
        )
        inserted.reply = TaskReply(text: "马上就好", createdAt: base.addingTimeInterval(15))

        let items = TranscriptTimelineItem.build(for: [wakeTask, inserted])
        let expected = SubagentWakePresentation.parse(wakeTask.userFacingPrompt).inlinePreview
        if case .reply(_, _, let quote, _) = items.last?.entry {
            #expect(quote == expected)
        } else {
            Issue.record("预期最后一条为带引用的父 Bot 回复")
        }
    }
}
