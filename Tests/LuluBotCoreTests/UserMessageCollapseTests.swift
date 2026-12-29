import CoreGraphics
import Foundation
import Testing
@testable import LuluBotCore

@Suite("UserMessageCollapse 长用户消息折叠与预览截断")
struct UserMessageCollapseTests {

    @Test("默认预览预算收紧为 400 字 / 10 行，匹配 180pt 折叠视口")
    func defaultPreviewBudgetMatchesFoldViewport() {
        #expect(UserMessageCollapse.defaultPreviewMaxCharacters == 400)
        #expect(UserMessageCollapse.defaultPreviewMaxLines == 10)
    }

    @Test("短文本不触发预览截断也不触发折叠")
    func shortTextDoesNotCollapse() {
        let segments: [MessageSegment] = [.text("你好，帮我看看这个问题")]
        let plan = UserMessageCollapse.makePlan(for: segments)

        #expect(!plan.isTruncatedForPreview)
        #expect(plan.collapsedSegments == segments)
        #expect(!UserMessageCollapse.shouldCollapse(measuredHeight: 42, isTruncatedForPreview: plan.isTruncatedForPreview))
        #expect(!UserMessageCollapse.shouldCollapse(measuredHeight: nil, isTruncatedForPreview: plan.isTruncatedForPreview))
    }

    @Test("自然高度在容差以内不折叠，超过阈值加容差触发折叠")
    func heightThresholdWithTolerance() {
        let maxHeight = UserMessageCollapse.defaultMaxHeight
        let tolerance = UserMessageCollapse.defaultOverflowTolerance

        #expect(!UserMessageCollapse.shouldCollapse(measuredHeight: maxHeight, isTruncatedForPreview: false))
        #expect(!UserMessageCollapse.shouldCollapse(measuredHeight: maxHeight + tolerance, isTruncatedForPreview: false))
        #expect(UserMessageCollapse.shouldCollapse(measuredHeight: maxHeight + tolerance + 1, isTruncatedForPreview: false))
    }

    @Test("超长单行文本按字符上限截断并强制触发折叠")
    func veryLongSingleLineTruncates() {
        let longText = String(repeating: "A", count: 25_000)
        let segments: [MessageSegment] = [.text(longText)]
        let plan = UserMessageCollapse.makePlan(for: segments)

        #expect(plan.isTruncatedForPreview)
        #expect(plan.collapsedSegments.plainText.count == UserMessageCollapse.defaultPreviewMaxCharacters)
        #expect(UserMessageCollapse.shouldCollapse(measuredHeight: nil, isTruncatedForPreview: plan.isTruncatedForPreview))
        // 原片段完整保留，拷贝原文不受预览截断影响
        #expect(segments.plainText.count == 25_000)
    }

    @Test("多行日志超过行数上限时按行截断")
    func multiLineLogTruncatesAtLineLimit() {
        let lines = (1...30).map { "line-\($0)" }
        let fullText = lines.joined(separator: "\n")
        let segments: [MessageSegment] = [.text(fullText)]
        let plan = UserMessageCollapse.makePlan(for: segments)

        #expect(plan.isTruncatedForPreview)
        let previewLines = plan.collapsedSegments.plainText.split(separator: "\n", omittingEmptySubsequences: false)
        #expect(previewLines.count == UserMessageCollapse.defaultPreviewMaxLines)
        #expect(previewLines.first == "line-1")
        #expect(previewLines.last == "line-\(UserMessageCollapse.defaultPreviewMaxLines)")
    }

    @Test("末尾仅有多余空行时不误判为预览截断")
    func trailingBlankLinesDoNotForceTruncate() {
        let lines = (1...UserMessageCollapse.defaultPreviewMaxLines).map { "row \($0)" }
        let text = lines.joined(separator: "\n") + "\n\n   "
        let plan = UserMessageCollapse.makePlan(for: [.text(text)])

        #expect(!plan.isTruncatedForPreview)
    }

    @Test("截断边界包含中文与复合 emoji 时不切碎字形簇")
    func truncationPreservesUnicodeGraphemeClusters() {
        let family = "👨‍👩‍👧‍👦"
        let flag = "🇨🇳"
        let text = String(repeating: "\(family)你好\(flag)", count: 400)
        let plan = UserMessageCollapse.makePlan(for: [.text(text)], maxCharacters: 17, maxLines: 10)

        #expect(plan.isTruncatedForPreview)
        let preview = plan.collapsedSegments.plainText
        #expect(preview.count == 17)
        #expect(text.hasPrefix(preview))
        // 验证 UTF-8 往返无损
        let roundTrip = String(decoding: Data(preview.utf8), as: UTF8.self)
        #expect(roundTrip == preview)
    }

    @Test("含内联胶囊的混排超长消息正确保留前段胶囊并截断后续长文")
    func mixedSegmentsWithInlineTokensTruncateSafely() {
        let token = InlineToken(kind: .file, title: "crash.log", symbol: "doc.text", openPathOrURL: "/tmp/crash.log")
        let logBody = (1...100).map { "Frame #\($0): 0x000000010000\($0)" }.joined(separator: "\n")
        let segments: [MessageSegment] = [
            .text("请帮忙分析 "),
            .token(token),
            .text("\n" + logBody)
        ]

        let plan = UserMessageCollapse.makePlan(for: segments)

        #expect(plan.isTruncatedForPreview)
        #expect(plan.collapsedSegments.inlineTokens == [token])
        #expect(plan.collapsedSegments.plainText.count < segments.plainText.count)
        // 完整原文仍包含全部 100 帧
        #expect(segments.plainText.contains("Frame #100"))
    }
}
