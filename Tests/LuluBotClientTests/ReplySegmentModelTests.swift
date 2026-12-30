import Foundation
import LuluBotClient
import LuluBotCore
import SwiftUI
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("长回复分片预编译与折叠态实体标注回归")
struct ReplySegmentModelTests {
    /// 后台预编译轮询上限（避免全量并发测试时主线程排队导致超时）
    private static let waitLimit: Duration = .seconds(10)

    private func longReply(prefix: String) -> String {
        let paragraphs = (1...25).map { idx in
            "第 \(idx) 段：" + String(repeating: "长回复正文内容", count: 12)
        }
        return prefix + "\n\n" + paragraphs.joined(separator: "\n\n")
    }

    @Test("长回复分片出行：相邻正文续块间距等于原生 Markdown 段落间距，且其余块保持原间距")
    func chunkedReplyRowSpacing() throws {
        var task = DispatchTask(
            id: "t-chunk", botId: "a", botName: "A", prompt: "问题", threadId: "a",
            createdAt: Date(timeIntervalSince1970: 0)
        )
        task.status = .completed
        let markdown = longReply(prefix: "开头")
        task.reply = TaskReply(text: markdown, createdAt: Date(timeIntervalSince1970: 1))
        let timeline = TranscriptTimelineItem.build(for: [task])
        let reply = try #require(timeline.first { $0.entry.isReply })
        let items = timeline.map { item in
            PreparedTranscriptItem(
                timelineItem: item,
                markdownBlocks: item.id == reply.id ? MarkdownCache.blocks(for: markdown) : [],
                attachments: [],
                imagePixelSizes: [:],
                reachableFilePaths: [],
                fileSubtitles: [:],
                userAttributedTexts: [:],
                replySegments: item.id == reply.id ? MarkdownDocument.replySegments(markdown) : [],
                isFullyPrepared: true
            )
        }
        let rows = TranscriptRowBuilder.rows(items, surfaces: [], showsReplyActions: false)
            .filter { $0.kind.replyId == reply.id }
        #expect(rows.count > 3)
        #expect(rows.allSatisfy {
            if case .replyMarkdown = $0.kind { return true }
            return false
        })
        #expect(rows.map(\.id) == (0..<rows.count).map { "\(reply.id)-b\($0)" })
        for index in 0..<(rows.count - 1) {
            #expect(rows[index].bottomPadding + rows[index + 1].topPadding == MarkdownCache.blockSpacing)
            #expect(TranscriptSpacing.gap(rows[index].block, rows[index + 1].block) == MarkdownCache.blockSpacing)
        }
    }

    @Test("replySegments 优先使用预编译分片；冷缓存超长回复不整段返回，短文保持整段")
    func replySegmentsPreferPreparedSegments() {
        let longText = String(repeating: "长", count: 1200)
        #expect(TranscriptRowBuilder.replySegments(
            text: longText,
            blocks: [],
            preparedSegments: [.markdown("甲"), .markdown("乙")]
        ) == [.markdown("甲"), .markdown("乙")])
        let fallback = TranscriptRowBuilder.replySegments(text: longText, blocks: [])
        #expect(fallback.count == 1)
        if case .markdown(let placeholder) = fallback.first {
            #expect(!placeholder.isEmpty)
            #expect(placeholder.count <= MarkdownDocument.defaultReplyPlaceholderCharacters)
            #expect(!placeholder.contains("\n"))
        } else {
            Issue.record("冷缓存长回复应产出极轻单行占位")
        }
        #expect(TranscriptRowBuilder.replySegments(text: "短文", blocks: []) == [.markdown("短文")])
    }

    @Test("BotConversationModel 后台预编译长回复分片并回填多块正文行")
    func modelPrecompilesLongReplySegments() async throws {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        var task = DispatchTask(
            id: "t-precompile-\(UUID().uuidString)", botId: "a", botName: "A", prompt: "问题", threadId: "a",
            createdAt: Date(timeIntervalSince1970: 0)
        )
        task.status = .completed
        let markdown = longReply(prefix: "唯一前缀 \(UUID().uuidString)")
        task.reply = TaskReply(text: markdown, createdAt: Date(timeIntervalSince1970: 1))
        model.update(tasks: [task])

        let replyId = "r-\(task.id)"
        let deadline = ContinuousClock.now + Self.waitLimit
        while ContinuousClock.now < deadline {
            let count = model.displayRows.filter { row in
                if case .replyMarkdown(let id, _) = row.kind, id == replyId { return true }
                return false
            }.count
            if count > 3 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let bodyRows = model.displayRows.filter { row in
            if case .replyMarkdown(let id, _) = row.kind, id == replyId { return true }
            return false
        }
        #expect(bodyRows.count > 3)
    }

    @Test("长用户消息折叠后的预览段同样生成链接标注，折叠态与展开态都能命中链接样式")
    func collapsedUserMessageFragmentsAnnotated() async throws {
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        let unique = UUID().uuidString
        let prompt = "请查看 https://example.com/\(unique) 然后再处理：" + String(repeating: "详细日志说明", count: 150)
        let task = DispatchTask(
            id: "u-\(unique)", botId: "a", botName: "A", prompt: prompt, threadId: "a",
            createdAt: Date(timeIntervalSince1970: 0), status: .completed
        )
        model.update(tasks: [task])

        let plan = UserMessageCollapse.makePlan(for: [.text(prompt)])
        #expect(plan.isTruncatedForPreview)
        let collapsed = try #require(TranscriptInlineTextView.Configuration.textFragments(plan.collapsedSegments).first)

        let deadline = ContinuousClock.now + Self.waitLimit
        var attributed: [String: AttributedString] = [:]
        while ContinuousClock.now < deadline {
            if let row = model.displayRows.first(where: { $0.id == "u-\(task.id)" }),
               case .userMessage(_, _, _, _, _, _, _, let texts) = row.kind {
                attributed = texts
                if texts[collapsed]?.runs.contains(where: { $0.link != nil }) == true,
                   texts[prompt]?.runs.contains(where: { $0.link != nil }) == true {
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(attributed[prompt]?.runs.contains { $0.link != nil } == true)
        #expect(attributed[collapsed]?.runs.contains { $0.link != nil } == true)
    }

    private func completedTask(id: String, at date: Date, prompt: String = "问题", reply: String) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: "a", botName: "A", prompt: prompt, threadId: "a",
            createdAt: date
        )
        task.status = .completed
        task.reply = TaskReply(text: reply, createdAt: date.addingTimeInterval(1))
        return task
    }

    @Test("冷缓存长回复占位保住 -b0：本地展开更早历史后立刻可定位")
    func coldLongReplyPlaceholderResolvesOnLocalExpand() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let longText = longReply(prefix: "唯一前缀 \(UUID().uuidString)")
        let tasks = (0..<22).map { idx in
            completedTask(
                id: "local-\(idx)",
                at: base.addingTimeInterval(Double(idx)),
                reply: idx == 0 ? longText : "短回复 \(idx)"
            )
        }
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: tasks)
        #expect(!model.displayRows.contains { $0.id == "r-local-0-b0" })

        let resolution = try #require(model.revealAndResolveRowId(for: .reply(taskId: "local-0")))
        #expect(resolution.rowId == "r-local-0-b0")
        #expect(resolution.didExpandHistory)
        let firstRow = try #require(model.displayRows.first { $0.id == "r-local-0-b0" })
        guard case .replyMarkdown(_, let placeholder) = firstRow.kind else {
            Issue.record("应为正文占位行")
            return
        }
        #expect(!placeholder.isEmpty)
        #expect(placeholder.count <= MarkdownDocument.defaultReplyPlaceholderCharacters)
    }

    @Test("冷缓存长回复占位保住 -b0：服务端回拉更早历史后立刻可定位")
    func coldLongReplyPlaceholderResolvesAfterServerHistoryFetch() async throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let longText = longReply(prefix: "唯一前缀 \(UUID().uuidString)")
        let oldTask = completedTask(id: "server-old", at: base, reply: longText)
        let recent = (0..<3).map { idx in
            completedTask(
                id: "server-recent-\(idx)",
                at: base.addingTimeInterval(Double(idx + 10)),
                reply: "短回复 \(idx)"
            )
        }
        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        model.earlierHistoryLoader = { _, _, _ in
            TaskHistoryPage(tasks: [oldTask], surfaces: [], hasMore: false)
        }
        model.update(tasks: recent)

        let resolution = try #require(await model.resolveRowIdIncludingHistory(for: .reply(taskId: oldTask.id)))
        #expect(resolution.rowId == "r-server-old-b0")
        let row = try #require(model.displayRows.first { $0.id == "r-server-old-b0" })
        guard case .replyMarkdown(_, let placeholder) = row.kind else {
            Issue.record("应为正文占位行")
            return
        }
        #expect(!placeholder.isEmpty)
        #expect(placeholder.count <= MarkdownDocument.defaultReplyPlaceholderCharacters)
    }

    @Test("377 个 a + 空格 + URL 折叠截断不产生错误链接，完整链接保留")
    func collapsedPreviewDoesNotCreateBrokenLink() async throws {
        let brokenURL = "https://example.com/docs/awesome"
        let unique = UUID().uuidString
        let prompt = String(repeating: "a", count: 377) + " " + brokenURL + " 末尾\(unique)"
        let plan = UserMessageCollapse.makePlan(for: [.text(prompt)])
        #expect(plan.isTruncatedForPreview)
        let prefix = try #require(TranscriptInlineTextView.Configuration.textFragments(plan.collapsedSegments).first)
        #expect(prefix.count == 400)
        #expect(prefix.hasSuffix("https://example.com/do"))

        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        let task = completedTask(id: "u-broken-\(unique)", at: Date(timeIntervalSince1970: 0), prompt: prompt, reply: "回复")
        model.update(tasks: [task])
        let texts = try await waitForUserTexts(model, taskId: task.id) { dict in
            dict[prompt]?.runs.contains { $0.link?.absoluteString == brokenURL } == true && dict[prefix] != nil
        }
        #expect(texts[prompt]?.runs.contains { $0.link?.absoluteString == brokenURL } == true)
        #expect(texts[prefix]?.runs.contains { $0.link != nil } == false)
    }

    @Test("折叠截断前的完整链接保留 .link，被腰斩的链接不残留")
    func collapsedPreviewKeepsCompleteLinkAndDropsCutLink() async throws {
        let completeURL = "https://example.com/ok"
        let brokenURL = "https://example.com/docs/awesome"
        let head = "请看 \(completeURL) 然后 "
        let cutLength = 22
        let aCount = 400 - head.count - 1 - cutLength
        #expect(aCount > 0)
        let unique = UUID().uuidString
        let prompt = head + String(repeating: "a", count: aCount) + " " + brokenURL + " 末尾\(unique)"
        let plan = UserMessageCollapse.makePlan(for: [.text(prompt)])
        let prefix = try #require(TranscriptInlineTextView.Configuration.textFragments(plan.collapsedSegments).first)
        #expect(prefix.count == 400)
        #expect(prefix.contains(completeURL))
        #expect(prefix.hasSuffix("https://example.com/do"))

        let model = BotConversationModel(botId: "a", fileExists: { _ in true }, showsReplyActions: false)
        let task = completedTask(id: "u-keep-\(unique)", at: Date(timeIntervalSince1970: 0), prompt: prompt, reply: "回复")
        model.update(tasks: [task])
        let texts = try await waitForUserTexts(model, taskId: task.id) { dict in
            dict[prompt]?.runs.contains { $0.link?.absoluteString == brokenURL } == true && dict[prefix] != nil
        }
        let links = texts[prefix]?.runs.compactMap { $0.link?.absoluteString } ?? []
        #expect(links == [completeURL])
        #expect(texts[prompt]?.runs.contains { $0.link?.absoluteString == brokenURL } == true)
    }

    private func waitForUserTexts(
        _ model: BotConversationModel,
        taskId: String,
        condition: ([String: AttributedString]) -> Bool
    ) async throws -> [String: AttributedString] {
        let deadline = ContinuousClock.now + Self.waitLimit
        var latest: [String: AttributedString] = [:]
        while ContinuousClock.now < deadline {
            if let row = model.displayRows.first(where: { $0.id == "u-\(taskId)" }),
               case .userMessage(_, _, _, _, _, _, _, let texts) = row.kind {
                latest = texts
                if condition(texts) { return texts }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return latest
    }
}
