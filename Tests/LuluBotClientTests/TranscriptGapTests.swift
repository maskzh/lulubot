import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotDesign

/// 块间距规则：组件零外边距，块间距只由 `TranscriptSpacing.gap(prev, next)` 给出，Mac（常驻操作栏行）与 iOS（无操作栏行）共用
@MainActor
@Suite("对话块间距：T0 块内 / T1 同一发言人连续 / T2 同轮换人 / T3 轮次之间 / T4 分隔")
struct TranscriptGapTests {
    private typealias Gap = DS.TranscriptGap
    /// Mac 悬停操作栏行高
    private static let barHeight = DS.Control.replyActionSize

    private static func task(
        _ id: String,
        at seconds: TimeInterval,
        reply: String? = "回复",
        botId: String = "a",
        groupId: String? = nil,
        status: DispatchTaskStatus = .completed
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: botId, botName: botId.uppercased(), prompt: "问题 \(id)", groupId: groupId, createdAt: Date(timeIntervalSince1970: seconds), status: status
        )
        if let reply {
            task.reply = TaskReply(text: "\(reply) \(id)", createdAt: Date(timeIntervalSince1970: seconds + 1))
        }
        return task
    }

    /// 按时间线展平；mac 为 true 时常驻操作栏行（Mac），否则不占位（iOS）
    private static func rows(
        _ tasks: [DispatchTask],
        surfaces: [BotSurface] = [],
        attachments: [String: [MediaReference]] = [:],
        parsesMarkdown: Bool = false,
        mac: Bool
    ) -> [TranscriptDisplayRow] {
        let items = TranscriptTimelineItem.build(for: tasks).map { item in
            let text: String? = if case .reply(_, let reply, _, _) = item.entry { reply.text } else { nil }
            return PreparedTranscriptItem(
                timelineItem: item,
                markdownBlocks: parsesMarkdown ? text.map { MarkdownCache.blocks(for: $0) } ?? [] : [],
                attachments: attachments[item.id] ?? [],
                imagePixelSizes: [:], reachableFilePaths: [], fileSubtitles: [:], userAttributedTexts: [:],
                isFullyPrepared: true
            )
        }
        return TranscriptRowBuilder.rows(items, surfaces: surfaces, showsReplyActions: mac)
    }

    /// 某行到下一行的总间距：上行下外补 + 下行上外补（内容块本身零内边距）
    private static func pad(_ rows: [TranscriptDisplayRow], _ id: String) throws -> CGFloat {
        let index = try #require(rows.firstIndex { $0.id == id }, "缺少行 \(id)：\(rows.map(\.id))")
        guard index + 1 < rows.count else { return 0 }
        return rows[index].bottomPadding + rows[index + 1].topPadding
    }

    // MARK: - 问答与操作栏

    @Test("问答：用户→回复 T2，回复→下一轮用户 T3（iOS 回复末行直接给 T3）")
    func questionAnswer() throws {
        let rows = Self.rows([Self.task("t1", at: 0), Self.task("t2", at: 10)], mac: false)
        #expect(rows.map(\.id) == ["sep-u-t1", "u-t1", "r-t1-b0", "u-t2", "r-t2-b0"])
        #expect(try Self.pad(rows, "sep-u-t1") == Gap.divider)
        #expect(try Self.pad(rows, "u-t1") == Gap.speakerChange)
        #expect(try Self.pad(rows, "r-t1-b0") == Gap.turn)
        #expect(try Self.pad(rows, "u-t2") == Gap.speakerChange)
    }

    @Test("Mac 操作栏计入 T3：正文→栏 0，栏→下一块 T3−栏高，总间距与 iOS 同档")
    func macActionBarCountsIntoTurnGap() throws {
        let rows = Self.rows([Self.task("t1", at: 0), Self.task("t2", at: 10)], mac: true)
        #expect(rows.map(\.id) == ["sep-u-t1", "u-t1", "r-t1-b0", "r-t1-act", "u-t2", "r-t2-b0", "r-t2-act"])
        #expect(try Self.pad(rows, "u-t1") == Gap.speakerChange)
        let bodyToBar = try Self.pad(rows, "r-t1-b0")
        let barToNext = try Self.pad(rows, "r-t1-act")
        #expect(bodyToBar == 0)
        #expect(barToNext == Gap.turn - Self.barHeight)
        #expect(bodyToBar + Self.barHeight + barToNext == Gap.turn)
    }

    @Test("末行底部写 0，首尾留白由列表 inset 统一给出（Mac 末行是操作栏时计入栏高）")
    func lastRowZeroAndListInsets() throws {
        let tasks = [Self.task("t1", at: 0)]
        let ios = Self.rows(tasks, mac: false)
        let mac = Self.rows(tasks, mac: true)
        #expect(ios.last?.bottomPadding == 0)
        #expect(mac.last?.bottomPadding == 0)
        let iosLast = try #require(ios.last?.block)
        let macLast = try #require(mac.last?.block)
        #expect(TranscriptSpacing.listBottomInset(after: iosLast) == Gap.listBottom)
        #expect(TranscriptSpacing.listBottomInset(after: macLast) + Self.barHeight == Gap.listBottom)
        #expect(TranscriptSpacing.topPadding(after: nil, for: .thinking) == Gap.listTop)
        // 首行上外补取列表顶部留白一半，末行下外补留 0 由列表按尾部留白补另一半
        #expect(ios.first?.topPadding == TranscriptSpacing.splitTop(Gap.listTop))
        #expect(ios.last?.bottomPadding == 0)
    }

    // MARK: - 同一发言人连续

    @Test("同一发言人连续 T1：主消息→追发、追发→追发、post→post→正式回复；用户→post 为 T2")
    func sameSpeakerRuns() throws {
        var task = Self.task("t1", at: 0, reply: nil)
        task.followUps = [
            TaskFollowUp(id: "fu1", prompt: "补充一", createdAt: Date(timeIntervalSince1970: 1)),
            TaskFollowUp(id: "fu2", prompt: "补充二", createdAt: Date(timeIntervalSince1970: 2)),
        ]
        task.postReplies = [
            TaskReply(text: "进展一", createdAt: Date(timeIntervalSince1970: 3)),
            TaskReply(text: "进展二", createdAt: Date(timeIntervalSince1970: 4)),
        ]
        task.reply = TaskReply(text: "结论", createdAt: Date(timeIntervalSince1970: 5))
        for mac in [false, true] {
            let rows = Self.rows([task], mac: mac)
            #expect(try Self.pad(rows, "u-t1") == Gap.sameSpeaker)
            #expect(try Self.pad(rows, "f-fu1") == Gap.sameSpeaker)
            #expect(try Self.pad(rows, "f-fu2") == Gap.speakerChange)
            #expect(try Self.pad(rows, "p-t1-0-b0") == Gap.sameSpeaker)
            #expect(try Self.pad(rows, "p-t1-1-b0") == Gap.sameSpeaker)
        }
    }

    @Test("回复到达前后用户消息下方间距不变：用户→思考中与用户→回复同为 T2")
    func userToThinkingEqualsUserToReply() throws {
        let running = Self.task("t1", at: 0, reply: nil, status: .running)
        let before = Self.rows([running], mac: true)
        let userBlock = try #require(before.last?.block)
        #expect(before.last?.id == "u-t1")
        // 行→尾行与相邻行一样平分间距
        #expect(TranscriptSpacing.topPadding(after: userBlock, for: .thinking) == TranscriptSpacing.splitTop(Gap.speakerChange))
        #expect(TranscriptSpacing.splitBottom(Gap.speakerChange) + TranscriptSpacing.topPadding(after: userBlock, for: .thinking) == Gap.speakerChange)
        let after = Self.rows([Self.task("t1", at: 0)], mac: true)
        #expect(try Self.pad(after, "u-t1") == Gap.speakerChange)
        // post 之后仍在思考：同一发言人连续
        var posted = running
        posted.postReplies = [TaskReply(text: "进展", createdAt: Date(timeIntervalSince1970: 2))]
        let postBlock = try #require(Self.rows([posted], mac: false).last?.block)
        #expect(TranscriptSpacing.topPadding(after: postBlock, for: .thinking) == TranscriptSpacing.splitTop(Gap.sameSpeaker))
        // 思考中→子代理是块内
        #expect(TranscriptSpacing.topPadding(after: .thinking, for: .subagents) == Gap.block)
        // 群聊：用户→输入中为同轮换人
        #expect(TranscriptSpacing.topPadding(after: userBlock, for: .groupTyping) == TranscriptSpacing.splitTop(Gap.speakerChange))
    }

    // MARK: - 块内

    @Test("块内 T0：引用→正文、来源标签→正文、分段、正文→附件 / Artifact / 挂载卡片")
    func blockInternalGaps() throws {
        // 引用：回复与原消息之间插入了别的任务
        var first = Self.task("q1", at: 0)
        first.reply = TaskReply(text: "迟到的回答", createdAt: Date(timeIntervalSince1970: 30))
        let quoted = Self.rows([first, Self.task("q2", at: 10)], mac: false)
        #expect(try Self.pad(quoted, "r-q1-hdr") == Gap.block)

        // 来源标签
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        var proactive = DispatchTask.proactiveMessage(for: bot, text: "定时早报", at: Date(timeIntervalSince1970: 100))
        proactive.status = .completed
        let pushed = Self.rows([proactive], mac: false)
        #expect(try Self.pad(pushed, "r-\(proactive.id)-proactive") == Gap.block)

        // 分段：独占一段的图片拆行
        var image = Self.task("s1", at: 0, reply: nil)
        image.reply = TaskReply(text: "看图\n\n![截图](/tmp/shot.png)\n\n结论", createdAt: Date(timeIntervalSince1970: 1))
        let segmented = Self.rows([image], parsesMarkdown: true, mac: false)
        #expect(try Self.pad(segmented, "r-s1-b0") == Gap.block)
        #expect(try Self.pad(segmented, "r-s1-b1") == Gap.block)

        // 正文→附件→Artifact→挂载卡片，Mac 最后一块→操作栏为 0
        var rich = Self.task("a1", at: 0, reply: nil)
        rich.reply = TaskReply(text: "做好了 [作品](artifact://demo)", createdAt: Date(timeIntervalSince1970: 1), surfaceIds: ["c1"])
        let file = MediaReference(kind: .file, title: "a.pdf", url: URL(fileURLWithPath: "/tmp/a.pdf"))
        let card = BotSurface(id: "c1", botId: "a", taskId: "a1", mode: .interactive, title: "卡片", components: [])
        for mac in [false, true] {
            let rows = Self.rows([rich, Self.task("a2", at: 10)], surfaces: [card], attachments: ["r-a1": [file]], mac: mac)
            #expect(try Self.pad(rows, "r-a1-b0") == Gap.block)
            #expect(try Self.pad(rows, "r-a1-att") == Gap.block)
            #expect(try Self.pad(rows, "r-a1-art") == Gap.block)
            if mac {
                #expect(try Self.pad(rows, "surface-c1") == 0)
                #expect(try Self.pad(rows, "r-a1-act") == Gap.turn - Self.barHeight)
            } else {
                #expect(try Self.pad(rows, "surface-c1") == Gap.turn)
            }
        }
    }

    // MARK: - 分隔

    @Test("分隔上下对称 T4：时间分隔与新话题分割线自身不带留白，间距全由行给出")
    func dividersAreSymmetric() throws {
        let reset = DispatchTask(
            id: "x1", botId: "a", botName: "A", prompt: "",
            createdAt: Date(timeIntervalSince1970: 3700), status: .contextReset
        )
        let tasks = [Self.task("t1", at: 0), Self.task("t2", at: 3600), reset, Self.task("t3", at: 3710)]
        let ios = Self.rows(tasks, mac: false)
        #expect(try Self.pad(ios, "r-t1-b0") == Gap.divider)
        #expect(try Self.pad(ios, "sep-u-t2") == Gap.divider)
        #expect(try Self.pad(ios, "r-t2-b0") == Gap.divider)
        #expect(try Self.pad(ios, "x-x1") == Gap.divider)
        let mac = Self.rows(tasks, mac: true)
        #expect(try Self.pad(mac, "sep-u-t2") == Gap.divider)
        #expect(try Self.pad(mac, "x-x1") == Gap.divider)
        // 操作栏在分隔上方时同样计入栏高（栏高超过 T4 时取 0，不出现负值）
        #expect(try Self.pad(mac, "r-t1-act") == max(0, Gap.divider - Self.barHeight))
    }

    // MARK: - 独立卡片

    @Test("时间序卡片（独立卡片）：前 T2，后接下一轮 T3、接回复 T2")
    func chronologicalCard() throws {
        let card = BotSurface(
            id: "k1", botId: "a", taskId: nil, mode: .blocking, status: .resolved, title: "已提交", components: [],
            createdAt: Date(timeIntervalSince1970: 5)
        )
        for mac in [false, true] {
            let rows = Self.rows([Self.task("t1", at: 0), Self.task("t2", at: 10)], surfaces: [card], mac: mac)
            let cardIndex = try #require(rows.firstIndex { $0.id == "surface-k1" })
            #expect(rows[cardIndex - 1].kind.replyId == "r-t1")
            #expect(rows[cardIndex + 1].id == "u-t2")
            let expectedBefore = mac ? max(0, Gap.speakerChange - Self.barHeight) : Gap.speakerChange
            #expect(try Self.pad(rows, rows[cardIndex - 1].id) == expectedBefore)
            #expect(try Self.pad(rows, "surface-k1") == Gap.turn)
        }
        // 未回复任务挂的卡片：用户→卡片 T2
        let pending = Self.task("p1", at: 0, reply: nil, status: .running)
        let linked = BotSurface(id: "k2", botId: "a", taskId: "p1", mode: .interactive, title: "问卷", components: [])
        let rows = Self.rows([pending], surfaces: [linked], mac: false)
        #expect(try Self.pad(rows, "u-p1") == Gap.speakerChange)
    }

    // MARK: - 群聊

    @Test("群聊与单聊同档：发言→Artifact T0、Artifact→操作栏 0；同一成员连续 T1、换成员 T2、成员→下一轮用户 T3")
    func groupChatMatchesSingleChat() throws {
        let post1 = Self.task("g-u1", at: 0, reply: nil, botId: "g", groupId: "g")
        let x1 = Self.task("x1", at: 1, reply: "看 [作品](artifact://demo)", botId: "x", groupId: "g")
        let x2 = Self.task("x2", at: 2, botId: "x", groupId: "g")
        let y1 = Self.task("y1", at: 3, botId: "y", groupId: "g")
        let post2 = Self.task("g-u2", at: 10, reply: nil, botId: "g", groupId: "g")
        let tasks = [post1, x1, x2, y1, post2]
        let ios = Self.rows(tasks, mac: false)
        #expect(try Self.pad(ios, "u-g-u1") == Gap.speakerChange)
        // 发言头→正文为块内间距；同一成员连发合并发言头（x2 没有 -spk 行）
        #expect(try Self.pad(ios, "r-x1-spk") == Gap.block)
        #expect(try Self.pad(ios, "r-x1-b0") == Gap.block)
        #expect(try Self.pad(ios, "r-x1-art") == Gap.sameSpeaker)
        #expect(!ios.contains { $0.id == "r-x2-spk" })
        #expect(try Self.pad(ios, "r-x2-b0") == Gap.speakerChange)
        #expect(try Self.pad(ios, "r-y1-spk") == Gap.block)
        #expect(try Self.pad(ios, "r-y1-b0") == Gap.turn)
        let mac = Self.rows(tasks, mac: true)
        #expect(try Self.pad(mac, "r-x1-b0") == Gap.block)
        #expect(try Self.pad(mac, "r-x1-art") == 0)
        #expect(try Self.pad(mac, "r-x1-act") == max(0, Gap.sameSpeaker - Self.barHeight))
        #expect(try Self.pad(mac, "r-y1-act") == Gap.turn - Self.barHeight)
    }

    // MARK: - notice 与主动推送

    @Test("用户→notice T1（紧贴用户消息），notice→本轮回复 T2，notice→下一轮 T3")
    func noticeGaps() throws {
        var failed = Self.task("f1", at: 0, reply: nil, status: .failed)
        failed.errorMessage = "额度用尽"
        let rows = Self.rows([failed, Self.task("t2", at: 10)], mac: false)
        #expect(try Self.pad(rows, "u-f1") == Gap.sameSpeaker)
        #expect(try Self.pad(rows, "n-f1") == Gap.turn)
        let cancelled = Self.task("c1", at: 20, status: .cancelled)
        let withReply = Self.rows([cancelled], mac: false)
        #expect(try Self.pad(withReply, "u-c1") == Gap.sameSpeaker)
        #expect(try Self.pad(withReply, "n-c1") == Gap.speakerChange)
    }

    @Test("主动推送：竖条覆盖块内行且连续，末行间距在竖条外；推送→下一轮 T3")
    func proactiveBarStaysContinuous() throws {
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        var proactive = DispatchTask.proactiveMessage(for: bot, text: "早报", at: Date(timeIntervalSince1970: 0))
        proactive.status = .completed
        let file = MediaReference(kind: .file, title: "a.pdf", url: URL(fileURLWithPath: "/tmp/a.pdf"))
        let rows = Self.rows([proactive, Self.task("t2", at: 10)], attachments: ["r-\(proactive.id)": [file]], mac: false)
        let barRows = rows.filter { $0.proactiveBar != nil }
        #expect(barRows.map(\.proactiveBar) == [.first, .middle, .last])
        // 块内与轮次间距对半分给上下两行的外补
        #expect(barRows[0].bottomPadding == TranscriptSpacing.splitBottom(Gap.block))
        #expect(barRows[1].bottomPadding == TranscriptSpacing.splitBottom(Gap.block))
        #expect(barRows[1].topPadding == TranscriptSpacing.splitTop(Gap.block))
        #expect(barRows[2].topPadding == TranscriptSpacing.splitTop(Gap.block))
        #expect(barRows[2].bottomPadding == TranscriptSpacing.splitBottom(Gap.turn))
    }

    @Test("统一外补模型：内容块零内边距，相邻块间距上下平分给两行外补，总间距不变")
    func outerPaddingSplitsEveryGapEvenly() throws {
        var postTask = Self.task("t1", at: 0, reply: nil, status: .running)
        postTask.postReplies = [TaskReply(text: "进展", createdAt: Date(timeIntervalSince1970: 2))]
        var pending = Self.task("p0", at: 20, reply: nil, status: .running)
        pending.followUps = [TaskFollowUp(id: "fu1", prompt: "补充", createdAt: Date(timeIntervalSince1970: 21))]
        let rows = Self.rows([postTask, Self.task("t2", at: 10), pending], mac: false)
        #expect(rows.first?.topPadding == TranscriptSpacing.splitTop(Gap.listTop))
        #expect(rows.last?.bottomPadding == 0)
        for index in rows.indices {
            if index > 0 {
                let gap = TranscriptSpacing.gap(rows[index - 1].block, rows[index].block)
                #expect(rows[index].topPadding == TranscriptSpacing.splitTop(gap))
                #expect(rows[index - 1].bottomPadding == TranscriptSpacing.splitBottom(gap))
            }
            if index + 1 < rows.count {
                let gap = TranscriptSpacing.gap(rows[index].block, rows[index + 1].block)
                #expect(rows[index].bottomPadding == TranscriptSpacing.splitBottom(gap))
                #expect(rows[index + 1].topPadding == TranscriptSpacing.splitTop(gap))
                #expect(try Self.pad(rows, rows[index].id) == gap)
            }
        }
    }

    @Test("列表尾部上下文：末行取底部留白一半，紧跟尾行时与尾行上留白平分间距")
    func resolvingTrailingSplitsOuterPadding() {
        let block = TranscriptBlock(role: .reply, taskId: "t")
        let row = TranscriptDisplayRow(id: "r1", kind: .replyMarkdown(replyId: "x", markdown: "hi"), block: block)
        let last = row.resolvingTrailing(isLast: true, followingWorkingBlock: nil)
        #expect(last.bottomPadding == TranscriptSpacing.splitBottom(Gap.listBottom))
        let withTail = row.resolvingTrailing(isLast: false, followingWorkingBlock: .thinking)
        let gap = TranscriptSpacing.gap(block, .thinking)
        #expect(withTail.bottomPadding == TranscriptSpacing.splitBottom(gap))
        #expect(withTail.bottomPadding + TranscriptSpacing.topPadding(after: block, for: .thinking) == gap)
        #expect(row.resolvingTrailing(isLast: false, followingWorkingBlock: nil).bottomPadding == 0)
    }
}
