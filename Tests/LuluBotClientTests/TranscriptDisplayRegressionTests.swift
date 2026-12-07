import Foundation
import LuluBotClient
import LuluBotCore
import SwiftUI
import Testing
@testable import LuluBotDesign

@MainActor
@Suite("对话流冷启动与思考态渲染回归")
struct TranscriptDisplayRegressionTests {
    @Test("冷启动快照先发 .bots 后发 .tasks 时，不把历史最后一条回复误判为新到达回复")
    func coldSnapshotBotsBeforeTasksDoesNotTriggerArrival() async throws {
        let mirror = EngineMirror()
        let models = ConversationModels(mirror: mirror, chatFontSize: .mobile, showsReplyActions: false)
        let bot = Bot(id: "cold-snap-bot", name: "ColdBot", agentId: "codex", workspacePath: "/tmp/cold")
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        // 模拟 EngineSnapshot.events 顺序：先 .bots，再 .tasks（此时 hasLoadedSnapshot 仍为 false）
        mirror.apply(.bots([bot]))
        models.apply(.bots([bot]))

        var historical = DispatchTask(
            id: "hist-\(UUID().uuidString)",
            botId: bot.id,
            botName: bot.name,
            prompt: "历史问题",
            inboxDirPath: "/tmp/hist",
            createdAt: baseDate,
            completedAt: baseDate.addingTimeInterval(3),
            status: .completed,
            reply: TaskReply(text: "历史冷缓存回复 \(UUID().uuidString)\n\n第二段", createdAt: baseDate.addingTimeInterval(3))
        )
        mirror.apply(.tasks([historical]))
        models.apply(.tasks([historical]))

        let model = models.model(for: bot.id)
        #expect(model.arrivedReplyId == nil)

        // 等待后台预编译完成：历史回复仍不应发布为新到达回复
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.arrivedReplyId == nil)

        // 后续真正的新回复仍可正常触发 arrivedReplyId
        let fresh = DispatchTask(
            id: "fresh-\(UUID().uuidString)",
            botId: bot.id,
            botName: bot.name,
            prompt: "新问题",
            inboxDirPath: "/tmp/fresh",
            createdAt: baseDate.addingTimeInterval(60),
            completedAt: baseDate.addingTimeInterval(62),
            status: .completed,
            reply: TaskReply(text: "真正的新回复 \(UUID().uuidString)", createdAt: baseDate.addingTimeInterval(62))
        )
        historical.status = .completed
        mirror.apply(.tasks([fresh, historical]))
        models.apply(.tasks([fresh, historical]))
        for _ in 0..<100 where model.arrivedReplyId == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.arrivedReplyId == "r-\(fresh.id)")
    }

    @Test("ShimmerLabel 同步 CATextLayer 的 fontSize 与 font，避免截断时使用默认 36pt 导致基线下沉横切")
    func shimmerLayersSyncFontAndFontSize() {
        let view = ShimmerLabelView(frame: CGRect(x: 0, y: 0, width: 160, height: 24))
        #if canImport(AppKit)
        view.text = "运行 swift test --filter TranscriptScrollStateTests"
        let expectedSize = ShimmerLabel.font.pointSize
        #else
        let font = ShimmerLabel.font(for: .medium)
        view.update(text: "运行 swift test --filter TranscriptScrollStateTests", font: font)
        let expectedSize = font.pointSize
        #endif

        #expect(view.layers.base.fontSize == expectedSize)
        #expect(view.layers.mask.fontSize == expectedSize)
        #expect(view.layers.base.font != nil)
        #expect(view.layers.mask.font != nil)
        #expect(view.layers.base.foregroundColor != nil)
        #expect(view.layers.mask.foregroundColor != nil)
        #expect(view.layers.base.fontSize < 30)
    }

    @Test("ShimmerLabel.fittedSize 直接按最新文本测量并受限于提议宽度")
    func shimmerFittedSizeClampsToProposal() {
        let longText = "运行 swift test --filter TranscriptScrollStateTests"
        let full = ShimmerLabel.fittedSize(for: longText, font: ShimmerLabel.font, proposedWidth: nil)
        #expect(full.width > 120)
        #expect(full.height > 10)

        let clamped = ShimmerLabel.fittedSize(for: longText, font: ShimmerLabel.font, proposedWidth: 120)
        #expect(clamped.width == 120)
        #expect(clamped.height == full.height)
    }
}
