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
            #expect(rows[index].bottomPadding + rows[index + 1].topPadding == MarkdownView.blockSpacing)
            #expect(TranscriptSpacing.gap(rows[index].block, rows[index + 1].block) == MarkdownView.blockSpacing)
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
        #expect(TranscriptRowBuilder.replySegments(text: longText, blocks: []).isEmpty)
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
}
