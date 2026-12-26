import Foundation
import Testing
@testable import LuluBotCore

@Suite("对话时间线展开与布局契约")
struct TranscriptTimelineTests {
    private static func makeTask(
        botId: String = "b1",
        prompt: String,
        status: DispatchTaskStatus = .completed,
        fromBotId: String? = nil,
        senderBotId: String? = nil,
        createdAt: Date
    ) -> DispatchTask {
        DispatchTask(
            botId: botId,
            botName: "Bot",
            prompt: prompt,
            fromBotId: fromBotId,
            senderBotId: senderBotId, threadId: botId,
            createdAt: createdAt,
            status: status
        )
    }

    @Test("按时间稳定展开用户消息、插话、过程回复与最终回复（间距不在时间线层计算）")
    func timelineExpansion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = Self.makeTask(prompt: "帮我查一下日志", createdAt: base)
        task.followUps = [
            TaskFollowUp(id: "fu-1", prompt: "顺便看下错误码", createdAt: base.addingTimeInterval(10))
        ]
        task.postReplies = [
            TaskReply(text: "正在拉取日志…", createdAt: base.addingTimeInterval(20))
        ]
        task.reply = TaskReply(text: "已查明原因", createdAt: base.addingTimeInterval(35))
        task.status = .completed

        let items = TranscriptTimelineItem.build(for: [task])
        #expect(items.count == 4)
        #expect(items[0].id == "u-\(task.id)")
        #expect(items[0].timeSeparatorDate == base)
        #expect(items[1].id == "f-fu-1")
        #expect(items[1].timeSeparatorDate == nil)
        #expect(items[2].id == "p-\(task.id)-0")
        #expect(items[3].id == "r-\(task.id)")
    }

    @Test("间隔超过 30 分钟插入时间分隔，中间插入其他任务时回复带原消息引用")
    func separatorAndCrossTaskQuote() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var first = Self.makeTask(prompt: "第一个问题\n换行说明", createdAt: base)
        first.reply = TaskReply(text: "第一个回答", createdAt: base.addingTimeInterval(2400))

        var second = Self.makeTask(prompt: "第二个问题", createdAt: base.addingTimeInterval(2000))
        second.reply = TaskReply(text: "第二个回答", createdAt: base.addingTimeInterval(2010))

        let items = TranscriptTimelineItem.build(for: [first, second])
        // 顺序：first.user(0) -> second.user(2000, >1800s 有分隔) -> second.reply(2010) -> first.reply(2400, 带引用)
        #expect(items.map(\.id) == ["u-\(first.id)", "u-\(second.id)", "r-\(second.id)", "r-\(first.id)"])
        #expect(items[1].timeSeparatorDate == second.createdAt)
        if case .reply(_, _, let quote, _) = items[3].entry {
            #expect(quote == "第一个问题 换行说明")
        } else {
            Issue.record("预期最后一条为带引用的回复")
        }
    }

    @Test("回传给其他 Bot 的回复不在本对话重复显示；上下文重置条目不产生时间分隔")
    func skipsForwardedReplyAndResetSeparator() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var forwarded = Self.makeTask(prompt: "协助排查", fromBotId: "b2", senderBotId: "b2", createdAt: base)
        forwarded.reply = TaskReply(text: "排查完毕", createdAt: base.addingTimeInterval(5))

        let reset = Self.makeTask(prompt: "", status: .contextReset, createdAt: base.addingTimeInterval(4000))
        let items = TranscriptTimelineItem.build(for: [forwarded, reset])
        #expect(items.map(\.id) == ["u-\(forwarded.id)", "x-\(reset.id)"])
        #expect(items[1].timeSeparatorDate == nil)
    }

    @Test("Bot 主动消息不产生用户气泡、不加引用，作为正式回复显示")
    func proactiveMessageShowsOnlyReplyWithoutQuote() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var normal = Self.makeTask(prompt: "早安", createdAt: base)
        normal.reply = TaskReply(text: "早上好", createdAt: base.addingTimeInterval(5))
        let bot = Bot(id: "b1", name: "Bot", agentId: "p", workspacePath: "/tmp/b")
        var proactive = DispatchTask.proactiveMessage(for: bot, text: "定时早报", at: base.addingTimeInterval(60))
        proactive.status = .completed

        let items = TranscriptTimelineItem.build(for: [normal, proactive])
        #expect(items.map(\.id) == ["u-\(normal.id)", "r-\(normal.id)", "r-\(proactive.id)"])
        if case .reply(_, let reply, let quote, let postIndex) = items[2].entry {
            #expect(reply.text == "定时早报")
            #expect(quote == nil)
            #expect(postIndex == nil)
        } else {
            Issue.record("预期主动消息直接展示为无引用的正式回复")
        }
    }

    @Test("DispatchTask.proactiveMessage 以单一 label 字段标记主动推送并支持往返编解码")
    func proactiveLabelFactoryAndCodable() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let bot = Bot(id: "b1", name: "Bot", agentId: "p", workspacePath: "/tmp/b")

        let labeled = DispatchTask.proactiveMessage(for: bot, text: "收到 2 条新消息", label: "  飞书轮询  ", at: base)
        #expect(labeled.isProactive == true)
        #expect(labeled.label == "飞书轮询")

        let blankLabel = DispatchTask.proactiveMessage(for: bot, text: "提醒", label: "   ", at: base)
        #expect(blankLabel.isProactive == true)
        #expect(blankLabel.label == "")

        let defaultLabel = DispatchTask.proactiveMessage(for: bot, text: "早报", at: base)
        #expect(defaultLabel.isProactive == true)
        #expect(defaultLabel.label == "")

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        // 编码只写 label，不写 isProactive；往返编解码保持一致
        let encoded = try encoder.encode(labeled)
        let jsonObject = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(jsonObject["label"] as? String == "飞书轮询")
        #expect(jsonObject["isProactive"] == nil)
        let roundTripped = try decoder.decode(DispatchTask.self, from: encoded)
        #expect(roundTripped == labeled)
        #expect(roundTripped.label == "飞书轮询")
        #expect(roundTripped.isProactive == true)

        // 空字符串 label 往返编解码仍保持主动推送语义
        let emptyEncoded = try encoder.encode(defaultLabel)
        let emptyRoundTripped = try decoder.decode(DispatchTask.self, from: emptyEncoded)
        #expect(emptyRoundTripped.label == "")
        #expect(emptyRoundTripped.isProactive == true)

        // 普通任务缺省 label 解码为 nil
        let normal = DispatchTask(botId: "b1", botName: "Bot", prompt: "你好", threadId: "b1",  createdAt: base)
        let normalRoundTripped = try decoder.decode(DispatchTask.self, from: try encoder.encode(normal))
        #expect(normalRoundTripped.label == nil)
        #expect(normalRoundTripped.isProactive == false)
    }

    @Test("主动推送胶囊标签支持中英双语本地化与定时任务前缀实时切换")
    func localizedProactiveLabelBilingual() {
        // 1. 空标签默认回落
        for empty in [nil, "", "   "] as [String?] {
            #expect(DispatchTask.localizedProactiveLabel(empty, language: .zhHans) == "主动推送")
            #expect(DispatchTask.localizedProactiveLabel(empty, language: .en) == "Proactive")
        }

        // 2. 纯「定时任务」/「Scheduled Task」前缀（含大小写与尾随空分隔符）
        for bare in ["定时任务", "Scheduled Task", "scheduled task", "定时任务 · ", "Scheduled Task: "] {
            #expect(DispatchTask.localizedProactiveLabel(bare, language: .zhHans) == "定时任务")
            #expect(DispatchTask.localizedProactiveLabel(bare, language: .en) == "Scheduled Task")
        }

        // 3. 带任务名的中文/英文前缀（支持常见分隔符）
        for zhVariant in ["定时任务 · 早报", "定时任务·早报", "定时任务：早报", "定时任务: 早报", "定时任务 - 早报"] {
            #expect(DispatchTask.localizedProactiveLabel(zhVariant, language: .zhHans) == "定时任务 · 早报")
            #expect(DispatchTask.localizedProactiveLabel(zhVariant, language: .en) == "Scheduled Task · 早报")
        }
        for enVariant in ["Scheduled Task · Daily Digest", "scheduled task: Daily Digest", "Scheduled Task - Daily Digest"] {
            #expect(DispatchTask.localizedProactiveLabel(enVariant, language: .zhHans) == "定时任务 · Daily Digest")
            #expect(DispatchTask.localizedProactiveLabel(enVariant, language: .en) == "Scheduled Task · Daily Digest")
        }

        // 4. 非定时任务前缀或无分隔符的自定义短语原样保留
        for custom in ["飞书轮询", "GitHub Webhook", "定时任务汇总", "Scheduled Tasks Overview"] {
            #expect(DispatchTask.localizedProactiveLabel(custom, language: .zhHans) == custom)
            #expect(DispatchTask.localizedProactiveLabel(custom, language: .en) == custom)
        }
    }

    @Test("ImagePixelSize.fitSize：小图不放大，大图按宽高比严格收敛在边界内")
    func imageFitSizeContract() {
        // 小图（200×100 px @2x = 100×50 pt）：保持 100×50，不拉伸到 360×260
        let small = ImagePixelSize.fitSize(pixelSize: CGSize(width: 200, height: 100), maxWidth: 360, maxHeight: 260)
        #expect(small == CGSize(width: 100, height: 50))

        // 宽图（1600×800 px @2x = 800×400 pt）：受 maxWidth=360 约束 → 360×180
        let wide = ImagePixelSize.fitSize(pixelSize: CGSize(width: 1600, height: 800), maxWidth: 360, maxHeight: 260)
        #expect(wide == CGSize(width: 360, height: 180))

        // 竖图（800×2000 px @2x = 400×1000 pt）：受 maxHeight=260 约束 → 104×260
        let tall = ImagePixelSize.fitSize(pixelSize: CGSize(width: 800, height: 2000), maxWidth: 360, maxHeight: 260)
        #expect(tall == CGSize(width: 104, height: 260))
    }

    @Test("ChatFontSize 默认标准 14pt、步进边界与旧配置兼容解码，以及 ⌘+ / ⌘- / ⌘0 快捷键")
    func chatFontSizeAndShortcuts() throws {
        // 缺省字段的旧版 JSON 默认解码为标准 14pt
        let decoded = try JSONDecoder().decode(ClientPreferences.self, from: Data("{}".utf8))
        #expect(decoded.chatFontSize == .medium)
        #expect(decoded.chatFontSize.bodyPointSize == 14)
        #expect(decoded.chatFontSize.codePointSize == 13)
        #expect(ChatFontSize.small.decreased == .small)
        #expect(ChatFontSize.medium.increased == .large)
        #expect(ChatFontSize.extraLarge.increased == .extraLarge)

        // 主窗口与独立窗口均支持 ⌘+ / ⌘= / ⌘- / ⌘0，设置窗口不拦截
        for scope in [AppShortcutScope.mainChat, .standaloneBot] {
            #expect(KeyboardShortcutMatcher.appAction(keyCode: KeyboardShortcutMatcher.KeyCode.ansiEqual, characters: "=", modifiers: .command, scope: scope) == .increaseFontSize)
            #expect(KeyboardShortcutMatcher.appAction(keyCode: KeyboardShortcutMatcher.KeyCode.ansiEqual, characters: "+", modifiers: [.command, .shift], scope: scope) == .increaseFontSize)
            #expect(KeyboardShortcutMatcher.appAction(keyCode: KeyboardShortcutMatcher.KeyCode.ansiMinus, characters: "-", modifiers: .command, scope: scope) == .decreaseFontSize)
            #expect(KeyboardShortcutMatcher.appAction(keyCode: KeyboardShortcutMatcher.KeyCode.ansi0, characters: "0", modifiers: .command, scope: scope) == .resetFontSize)
        }
        #expect(KeyboardShortcutMatcher.appAction(keyCode: KeyboardShortcutMatcher.KeyCode.ansiEqual, characters: "=", modifiers: .command, scope: .settings) == nil)
    }

    @Test("跳转目标行 ID 解析：区分用户消息行与正式回复首行（跳过过程说明 post）")
    func jumpResolverRowIds() {
        struct MockRow {
            let id: String
            let replyId: String?
        }

        let rows: [MockRow] = [
            MockRow(id: "sep-u-t1", replyId: nil),
            MockRow(id: "u-t1", replyId: nil),
            MockRow(id: "p-t1-0-b0", replyId: "p-t1-0"),
            MockRow(id: "r-t1-hdr", replyId: "r-t1"),
            MockRow(id: "r-t1-b0", replyId: "r-t1"),
            MockRow(id: "r-t1-act", replyId: "r-t1"),
            MockRow(id: "u-t2", replyId: nil),
            MockRow(id: "r-t2-b0", replyId: "r-t2"),
            MockRow(id: "r-t2-act", replyId: "r-t2")
        ]

        // 用户消息定位到 u-<taskId>
        #expect(TranscriptJumpResolver.resolveRowId(for: .userMessage(taskId: "t1"), in: rows, rowId: \.id, replyId: \.replyId) == "u-t1")
        // 有 header 的正式回复定位到首行 r-<taskId>-hdr，跳过 p-t1-0
        #expect(TranscriptJumpResolver.resolveRowId(for: .reply(taskId: "t1"), in: rows, rowId: \.id, replyId: \.replyId) == "r-t1-hdr")
        // 无 header 的正式回复定位到首个正文块 r-<taskId>-b0
        #expect(TranscriptJumpResolver.resolveRowId(for: .reply(taskId: "t2"), in: rows, rowId: \.id, replyId: \.replyId) == "r-t2-b0")
        // 过程消息定位到对应序号的 p-<taskId>-<postIndex> 首行，不误跳到正式回复
        #expect(TranscriptJumpResolver.resolveRowId(for: .post(taskId: "t1", postIndex: 0), in: rows, rowId: \.id, replyId: \.replyId) == "p-t1-0-b0")
        #expect(TranscriptJumpResolver.resolveRowId(for: .post(taskId: "t1", postIndex: 1), in: rows, rowId: \.id, replyId: \.replyId) == nil)
        // 不存在的目标返回 nil
        #expect(TranscriptJumpResolver.resolveRowId(for: .reply(taskId: "t99"), in: rows, rowId: \.id, replyId: \.replyId) == nil)

        // 高亮匹配规则：用户消息只匹配 u-<taskId>，追发匹配 f-<followUpId>，回复匹配同一 replyId 下所有扁平行
        #expect(TranscriptJumpTarget.userMessage(taskId: "t1").matches(rowId: "u-t1", replyId: nil))
        #expect(!TranscriptJumpTarget.userMessage(taskId: "t1").matches(rowId: "r-t1-b0", replyId: "r-t1"))
        #expect(TranscriptJumpTarget.followUp(taskId: "t1", followUpId: "fu1").matches(rowId: "f-fu1", replyId: nil))
        #expect(!TranscriptJumpTarget.followUp(taskId: "t1", followUpId: "fu1").matches(rowId: "u-t1", replyId: nil))
        #expect(TranscriptJumpTarget.reply(taskId: "t1").matches(rowId: "r-t1-hdr", replyId: "r-t1"))
        #expect(TranscriptJumpTarget.reply(taskId: "t1").matches(rowId: "r-t1-b0", replyId: "r-t1"))
        #expect(!TranscriptJumpTarget.reply(taskId: "t1").matches(rowId: "p-t1-0-b0", replyId: "p-t1-0"))
        #expect(TranscriptJumpTarget.post(taskId: "t1", postIndex: 0).matches(rowId: "p-t1-0-b0", replyId: "p-t1-0"))
        #expect(!TranscriptJumpTarget.post(taskId: "t1", postIndex: 0).matches(rowId: "r-t1-b0", replyId: "r-t1"))
    }

    @Test("单聊追发消息跳转目标可解析行 ID 并触发历史分页展开")
    func jumpResolverSupportsFollowUpTarget() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var tasks: [DispatchTask] = (0..<25).map { i in
            DispatchTask(
                id: "t-\(i)",
                botId: "b",
                botName: "Bot",
                prompt: "消息 \(i)", threadId: "b",
                createdAt: base.addingTimeInterval(Double(i * 10)),
                status: .completed
            )
        }
        tasks[2].followUps = [
            TaskFollowUp(id: "fu-old", prompt: "旧追发", createdAt: base.addingTimeInterval(22))
        ]
        let limit = TranscriptJumpResolver.requiredVisibleLimit(
            for: .followUp(taskId: "t-2", followUpId: "fu-old"),
            in: tasks,
            currentLimit: 20,
            pageSize: 20
        )
        #expect(limit == 25)
        let missing = TranscriptJumpResolver.requiredVisibleLimit(
            for: .followUp(taskId: "t-2", followUpId: "fu-missing"),
            in: tasks,
            currentLimit: 20,
            pageSize: 20
        )
        #expect(missing == nil)
    }

    @Test("跨历史分页展开计算：按页扩大可见轮数并过滤不可见/不存在目标")
    func jumpResolverPaginationExpansion() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var tasks: [DispatchTask] = (0..<45).map { i in
            var t = DispatchTask(
                id: "t-\(i)",
                botId: "b",
                botName: "Bot",
                prompt: "消息 \(i)", threadId: "b",
                createdAt: base.addingTimeInterval(Double(i * 10)),
                status: .completed
            )
            t.reply = TaskReply(text: "回复 \(i)", createdAt: base.addingTimeInterval(Double(i * 10 + 5)))
            return t
        }
        // 插入一条主动消息（无用户消息行）与一条无回复任务
        var proactive = DispatchTask(
            id: "t-pro",
            botId: "b",
            botName: "Bot",
            prompt: "", threadId: "b",
            createdAt: base.addingTimeInterval(500),
            status: .completed,
            label: ""
        )
        proactive.reply = TaskReply(text: "定时播报", createdAt: base.addingTimeInterval(500))
        let noReply = DispatchTask(
            id: "t-pending",
            botId: "b",
            botName: "Bot",
            prompt: "等待中", threadId: "b",
            createdAt: base.addingTimeInterval(510),
            status: .running
        )
        tasks.append(contentsOf: [proactive, noReply]) // 总计 47 条

        // 目标已在最近 20 条内：保持 currentLimit
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .userMessage(taskId: "t-40"), in: tasks, currentLimit: 20, pageSize: 20) == 20)
        // 目标在第 25 条（距末尾 22 条）：按 20 条一页扩到 40
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .reply(taskId: "t-25"), in: tasks, currentLimit: 20, pageSize: 20) == 40)
        // 目标在最早期第 0 条（距末尾 47 条）：扩到总长度 47（不超上限）
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .userMessage(taskId: "t-0"), in: tasks, currentLimit: 20, pageSize: 20) == 47)
        // 主动消息没有用户气泡，但有正式回复
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .userMessage(taskId: "t-pro"), in: tasks, currentLimit: 20, pageSize: 20) == nil)
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .reply(taskId: "t-pro"), in: tasks, currentLimit: 20, pageSize: 20) == 20)
        // 未回复任务不能跳转到 reply
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .reply(taskId: "t-pending"), in: tasks, currentLimit: 20, pageSize: 20) == nil)
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .userMessage(taskId: "t-pending"), in: tasks, currentLimit: 20, pageSize: 20) == 20)
        // 不存在的任务返回 nil
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .userMessage(taskId: "missing"), in: tasks, currentLimit: 20, pageSize: 20) == nil)

        // 只有过程消息、没有正式回复的任务可按 postIndex 定位；越界序号返回 nil
        var postOnly = DispatchTask(
            id: "t-post",
            botId: "b",
            botName: "Bot",
            prompt: "执行中", threadId: "b",
            createdAt: base.addingTimeInterval(600),
            status: .completed
        )
        postOnly.postReplies = [TaskReply(text: "步骤一", createdAt: base.addingTimeInterval(601))]
        tasks.append(postOnly)
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .reply(taskId: "t-post"), in: tasks, currentLimit: 20, pageSize: 20) == nil)
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .post(taskId: "t-post", postIndex: 0), in: tasks, currentLimit: 20, pageSize: 20) == 20)
        #expect(TranscriptJumpResolver.requiredVisibleLimit(for: .post(taskId: "t-post", postIndex: 1), in: tasks, currentLimit: 20, pageSize: 20) == nil)
    }

    @Test("A2UI 卡片回调任务识别为系统消息，且兼容未写入 isSystemEvent 的历史持久化记录")
    func systemEventMessageRecognitionAndBackwardCompatibility() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        // 新记录显式设置 isSystemEvent = true
        let newCallback = DispatchTask(
            botId: "b1",
            botName: "Bot",
            prompt: "[A2UI 卡片回调 surface_id=s1] 用户触发了动作「submit」",
            displayPrompt: "卡片操作：确认发布 · submit", threadId: "b1",
            createdAt: base,
            status: .completed,
            isSystemEvent: true
        )
        #expect(newCallback.isSystemMessage == true)

        // 历史记录未设置 isSystemEvent，但 prompt 匹配 A2UI 卡片回调前缀
        let legacyJSON = """
        {
          "id": "legacy-cb-1",
          "botId": "b1",
          "botName": "Bot",
          "prompt": "[A2UI 卡片回调 surface_id=s1] 用户触发了动作「approve」",
          "displayPrompt": "Card action: Deploy · approve",
          "inboxDirPath": "/tmp/inbox",
          "createdAt": "2025-01-01T00:00:00Z",
          "status": "completed"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedLegacy = try decoder.decode(DispatchTask.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.isSystemEvent == false)
        #expect(decodedLegacy.isSystemMessage == true)

        // 普通用户消息不是系统消息
        let normalUser = Self.makeTask(prompt: "帮我看下卡片操作日志", createdAt: base)
        #expect(normalUser.isSystemMessage == false)
    }

    @Test("A2UI 卡片排布：taskId == nil 的历史已提交卡片按时间顺序插入，不粘在时间线最末尾")
    func unlinkedSurfacePlacedChronologically() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var t1 = Self.makeTask(prompt: "第一轮问题", createdAt: base)
        t1.reply = TaskReply(text: "第一轮回复", createdAt: base.addingTimeInterval(10))
        var t2 = Self.makeTask(prompt: "第二轮问题", createdAt: base.addingTimeInterval(60))
        t2.reply = TaskReply(text: "第二轮回复", createdAt: base.addingTimeInterval(70))

        let items = TranscriptTimelineItem.build(for: [t1, t2])
        // 索引：0=u-t1(0s), 1=r-t1(10s), 2=u-t2(60s), 3=r-t2(70s)
        #expect(items.count == 4)

        let historicalSubmittedCard = BotSurface(
            id: "surf-old-unlinked",
            botId: "b1",
            taskId: nil,
            mode: .blocking,
            status: .resolved,
            title: "历史问卷",
            components: [],
            createdAt: base.addingTimeInterval(20)
        )

        let placement = TranscriptSurfacePlacement.plan(items: items, surfaces: [historicalSubmittedCard])
        #expect(placement.leading.isEmpty)
        #expect(placement.afterItemIndex[1]?.map(\.id) == ["surf-old-unlinked"])
        #expect(placement.afterItemIndex[3] == nil)
    }

    @Test("A2UI 卡片排布：taskId != nil 但对应任务不在当前可见窗口时，不泄露到时间线最末尾")
    func orphanLinkedSurfaceDoesNotLeakToBottom() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var visibleTask = Self.makeTask(prompt: "最新问题", createdAt: base.addingTimeInterval(100))
        visibleTask.reply = TaskReply(text: "最新回复", createdAt: base.addingTimeInterval(110))

        let items = TranscriptTimelineItem.build(for: [visibleTask])

        let hiddenTaskCard = BotSurface(
            id: "surf-hidden-task",
            botId: "b1",
            taskId: "task-not-in-visible-window",
            mode: .interactive,
            status: .active,
            title: "更早分页卡片",
            components: [],
            createdAt: base.addingTimeInterval(10)
        )
        let preResetUnlinkedCard = BotSurface(
            id: "surf-pre-reset-unlinked",
            botId: "b1",
            taskId: nil,
            mode: .blocking,
            status: .resolved,
            title: "重置前独立卡片",
            components: [],
            createdAt: base.addingTimeInterval(10)
        )

        // 场景 A：存在未加载更早分页（hasHiddenHistory = true）
        let pagedPlacement = TranscriptSurfacePlacement.plan(
            items: items,
            surfaces: [hiddenTaskCard, preResetUnlinkedCard],
            hasHiddenHistory: true
        )
        #expect(pagedPlacement.leading.isEmpty)
        #expect(pagedPlacement.afterItemIndex.isEmpty)

        // 场景 B：当前窗口以 reset 分割线开头，早于窗口起点的独立卡片与孤立 taskId 卡片均不泄露
        let reset = Self.makeTask(prompt: "", status: .contextReset, createdAt: base.addingTimeInterval(50))
        let resetItems = TranscriptTimelineItem.build(for: [reset, visibleTask])
        let resetPlacement = TranscriptSurfacePlacement.plan(
            items: resetItems,
            surfaces: [hiddenTaskCard, preResetUnlinkedCard],
            hasHiddenHistory: false
        )
        #expect(resetPlacement.leading.isEmpty)
        #expect(resetPlacement.afterItemIndex.isEmpty)
    }

    @Test("A2UI 卡片排布：带 taskId 的 blocking 卡片在任务未回复与已回复两阶段均稳定锚定在 createdAt 原位，且不在可见窗口时不泄露")
    func linkedBlockingSurfaceStaysAtCreatedAtAcrossTaskLifecycle() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = Self.makeTask(prompt: "实现已读未读", createdAt: base)
        task.postReplies = [TaskReply(text: "先查一下现有设计", createdAt: base.addingTimeInterval(30))]
        task.followUps = [
            TaskFollowUp(
                id: "fu-1",
                prompt: "顺便也看下悬停按钮",
                createdAt: base.addingTimeInterval(120)
            )
        ]

        let blockingCard = BotSurface(
            id: "surf-blocking-linked",
            botId: "b1",
            taskId: task.id,
            mode: .blocking,
            status: .resolved,
            title: "确认交互细节",
            components: [],
            createdAt: base.addingTimeInterval(60),
            updatedAt: base.addingTimeInterval(90)
        )
        let interactiveCard = BotSurface(
            id: "surf-interactive-linked",
            botId: "b1",
            taskId: task.id,
            mode: .interactive,
            status: .active,
            title: "最终数据卡片",
            components: [],
            createdAt: base.addingTimeInterval(170)
        )

        // 阶段 1：task.reply == nil（0=user 0s, 1=post 30s, 2=followUp 120s）
        let pendingItems = TranscriptTimelineItem.build(for: [task])
        let pendingPlacement = TranscriptSurfacePlacement.plan(
            items: pendingItems,
            surfaces: [blockingCard, interactiveCard]
        )
        #expect(pendingPlacement.leading.isEmpty)
        #expect(pendingPlacement.afterItemIndex[1]?.map(\.id) == ["surf-blocking-linked"])
        #expect(pendingPlacement.byTaskId[task.id]?.map(\.id) == ["surf-interactive-linked"])
        #expect(pendingPlacement.inlineById["surf-blocking-linked"] == nil)

        // 阶段 2：task.reply != nil 且历史 reply.surfaceIds 混入了 blocking 卡片 ID
        // （0=user 0s, 1=post 30s, 2=followUp 120s, 3=reply 180s）
        task.status = .completed
        task.reply = TaskReply(
            text: "已完成全部改动",
            createdAt: base.addingTimeInterval(180),
            surfaceIds: ["surf-blocking-linked", "surf-interactive-linked"]
        )
        let completedItems = TranscriptTimelineItem.build(for: [task])
        let completedPlacement = TranscriptSurfacePlacement.plan(
            items: completedItems,
            surfaces: [blockingCard, interactiveCard]
        )
        #expect(completedPlacement.leading.isEmpty)
        #expect(completedPlacement.afterItemIndex[1]?.map(\.id) == ["surf-blocking-linked"])
        #expect(completedPlacement.afterItemIndex[3] == nil)
        #expect(completedPlacement.byTaskId[task.id]?.map(\.id) == ["surf-interactive-linked"])
        #expect(completedPlacement.inlineById["surf-blocking-linked"] == nil)
        #expect(completedPlacement.inlineById["surf-interactive-linked"]?.id == "surf-interactive-linked")

        // 阶段 3：关联任务不在当前可见窗口（分页隐藏或历史裁剪）时绝不泄露
        let newerTask = Self.makeTask(prompt: "下一轮问题", createdAt: base.addingTimeInterval(300))
        let newerItems = TranscriptTimelineItem.build(for: [newerTask])
        let hiddenPlacement = TranscriptSurfacePlacement.plan(
            items: newerItems,
            surfaces: [blockingCard],
            hasHiddenHistory: false
        )
        #expect(hiddenPlacement.leading.isEmpty)
        #expect(hiddenPlacement.afterItemIndex.isEmpty)
    }

    @Test("JumpHighlightTracker：触发、重复跳转同一目标递增版本号及超时自动复位")
    @MainActor
    func jumpHighlightTrackerFlashAndAutoClear() async throws {
        let tracker = JumpHighlightTracker(holdDuration: .milliseconds(80))
        #expect(tracker.highlightedTarget == nil)
        #expect(tracker.pulseRevision == 0)

        let userTarget = TranscriptJumpTarget.userMessage(taskId: "t1")
        tracker.flash(userTarget)
        #expect(tracker.highlightedTarget == userTarget)
        #expect(tracker.pulseRevision == 1)

        // 在超时前重复跳转到同一目标：版本号继续递增且重新计时，不会被第一次定时器提前清空
        try await Task.sleep(for: .milliseconds(45))
        tracker.flash(userTarget)
        #expect(tracker.highlightedTarget == userTarget)
        #expect(tracker.pulseRevision == 2)

        try await Task.sleep(for: .milliseconds(50))
        #expect(tracker.highlightedTarget == userTarget)

        // 切换到另一目标：更新目标并递增版本号
        let replyTarget = TranscriptJumpTarget.reply(taskId: "t1")
        tracker.flash(replyTarget)
        #expect(tracker.highlightedTarget == replyTarget)
        #expect(tracker.pulseRevision == 3)

        // 超过保持时长后自动复位为 nil，版本号保持不变避免误触发二次动画
        try await Task.sleep(for: .milliseconds(120))
        #expect(tracker.highlightedTarget == nil)
        #expect(tracker.pulseRevision == 3)
    }
}
