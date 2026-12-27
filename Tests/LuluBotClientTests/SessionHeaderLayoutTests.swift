#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("会话胶囊：超长名称截断不溢出")
@MainActor
struct SessionHeaderLayoutTests {
    /// 超长 Bot 名 / 话题名
    private static let longName = String(repeating: "很长的名字、", count: 20)

    private func fittingWidth<V: View>(_ view: V) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.width
    }

    private func fittingHeight<V: View>(_ view: V) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.height
    }

    @Test("顶栏定时任务与话题数徽标等高")
    func scheduleAndTopicBadgesHaveEqualHeight() {
        let scheduleHeight = fittingHeight(BotScheduleBadge(enabledCount: 2))
        let topicHeight = fittingHeight(BotTopicBadge(openCount: 3, hasOtherActivity: true))
        #expect(abs(scheduleHeight - topicHeight) < 0.001, "定时任务徽标高 \(scheduleHeight)，话题数徽标高 \(topicHeight)")
    }

    @Test("顶栏 Bot 胶囊：超长名字截断（含 Agent 图标与定时任务标签）")
    func botHeaderTruncatesLongName() {
        let bot = Bot(id: "b", name: Self.longName, agentId: "codex", workspacePath: "/tmp/group-layout", avatar: "🐱")
        let agent = ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)
        let plainWidth = fittingWidth(BotSessionHeader(bot: bot, status: BotRuntimeStatus(state: .idle), agent: nil))
        #expect(plainWidth <= DS.Control.sessionHeaderTitleMaxWidth + DS.Avatar.md + DS.Spacing.md * 2 + 40)

        let fullWidth = fittingWidth(BotSessionHeader(
            bot: bot,
            status: BotRuntimeStatus(state: .idle),
            agent: agent,
            enabledScheduleCount: 2
        ))
        // 带品牌图标和定时任务标签时同样受控截断，且比无图标版本略宽
        #expect(fullWidth > plainWidth)
        #expect(fullWidth <= DS.Control.sessionHeaderTitleMaxWidth + DS.Avatar.md + DS.Spacing.md * 2 + 96)
    }
}
#endif
