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

    @Test("BotConversationModel 端到端：带 taskId 的 blocking 卡片在回复前后均紧跟 createdAt 对应条目，不跳到首条用户消息或最终回复之后")
    func blockingSurfaceRowOrderStaysStableBeforeAndAfterReply() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = DispatchTask(
            id: "t-blocking-order",
            botId: "b1",
            botName: "Lulu",
            prompt: "排查阻塞卡片位置",
            inboxDirPath: "/tmp/t-blocking-order",
            createdAt: base,
            status: .running,
            followUps: [
                TaskFollowUp(
                    id: "fu-after-card",
                    prompt: "继续改一下",
                    inboxDirPath: "/tmp/fu-after-card",
                    createdAt: base.addingTimeInterval(120)
                )
            ],
            postReplies: [
                TaskReply(text: "先核对方案", createdAt: base.addingTimeInterval(30))
            ]
        )
        let blockingCard = BotSurface(
            id: "blk-mid",
            botId: "b1",
            taskId: task.id,
            mode: .blocking,
            status: .resolved,
            title: "确认细节",
            components: [],
            createdAt: base.addingTimeInterval(60),
            updatedAt: base.addingTimeInterval(90)
        )
        let interactiveCard = BotSurface(
            id: "int-final",
            botId: "b1",
            taskId: task.id,
            mode: .interactive,
            status: .active,
            title: "结果汇总",
            components: [],
            createdAt: base.addingTimeInterval(170)
        )

        let model = BotConversationModel(botId: "b1", fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [task])
        model.update(surfaces: [blockingCard, interactiveCard])

        func indexOf(_ predicate: (TranscriptDisplayRow) -> Bool) -> Int? {
            model.displayRows.firstIndex(where: predicate)
        }

        // 未 reply 前：user → post → blockingCard → followUp
        let postIdx1 = indexOf { $0.kind.replyId == "p-\(task.id)-0" }
        let cardIdx1 = indexOf { $0.id == "surface-blk-mid" }
        let followUpIdx1 = indexOf { $0.id == "f-fu-after-card" }
        #expect(postIdx1 != nil && cardIdx1 != nil && followUpIdx1 != nil)
        if let p = postIdx1, let c = cardIdx1, let f = followUpIdx1 {
            #expect(p < c && c < f)
        }

        // 已 reply（即使 reply.surfaceIds 含历史 blockingCard ID）：
        // user → post → blockingCard → followUp → reply → interactiveCard
        task.status = .completed
        task.reply = TaskReply(
            text: "最终结论",
            createdAt: base.addingTimeInterval(180),
            surfaceIds: ["blk-mid", "int-final"]
        )
        model.update(tasks: [task])

        let postIdx2 = indexOf { $0.kind.replyId == "p-\(task.id)-0" }
        let cardIdx2 = indexOf { $0.id == "surface-blk-mid" }
        let followUpIdx2 = indexOf { $0.id == "f-fu-after-card" }
        let replyIdx2 = indexOf { $0.kind.replyId == "r-\(task.id)" }
        let interactiveIdx2 = indexOf { $0.id == "surface-int-final" }
        #expect(postIdx2 != nil && cardIdx2 != nil && followUpIdx2 != nil && replyIdx2 != nil && interactiveIdx2 != nil)
        if let p = postIdx2, let c = cardIdx2, let f = followUpIdx2, let r = replyIdx2, let i = interactiveIdx2 {
            #expect(p < c && c < f && f < r && r < i)
        }
    }
}
