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
            senderBotId: senderBotId,
            inboxDirPath: "/tmp/inbox",
            createdAt: createdAt,
            status: status
        )
    }

    @Test("按时间稳定展开用户消息、插话、过程回复与最终回复，并标记最新正式回复")
    func timelineExpansionAndLatestReply() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = Self.makeTask(prompt: "帮我查一下日志", createdAt: base)
        task.followUps = [
            TaskFollowUp(id: "fu-1", prompt: "顺便看下错误码", inboxDirPath: "/tmp/inbox", createdAt: base.addingTimeInterval(10))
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
        #expect(items[0].isFirstEntry == true)
        #expect(items[1].id == "f-fu-1")
        #expect(items[1].timeSeparatorDate == nil)
        #expect(items[2].id == "p-\(task.id)-0")
        #expect(items[2].isLatestReply == false)
        #expect(items[2].bottomSpacing == .md)
        #expect(items[3].id == "r-\(task.id)")
        #expect(items[3].isLatestReply == true)
        #expect(items[3].bottomSpacing == .lg)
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
        #expect(items[2].isLatestReply == true)
        #expect(items[2].bottomSpacing == .lg)
        if case .reply(_, let reply, let quote, let postIndex) = items[2].entry {
            #expect(reply.text == "定时早报")
            #expect(quote == nil)
            #expect(postIndex == nil)
        } else {
            Issue.record("预期主动消息直接展示为无引用的正式回复")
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
        let decoded = try JSONDecoder().decode(FeatureSettings.self, from: Data("{}".utf8))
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
}
