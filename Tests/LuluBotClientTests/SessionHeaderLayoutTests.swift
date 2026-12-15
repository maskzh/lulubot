#if os(macOS)
import AppKit
import LuluBotCore
@testable import LuluBotDesign
import SwiftUI
import Testing

@Suite("会话胶囊：超长名称截断不溢出")
@MainActor
struct SessionHeaderLayoutTests {
    /// 超长群名 / Bot 名
    private static let longName = String(repeating: "很长的名字、", count: 20)

    private func fittingWidth<V: View>(_ view: V) -> CGFloat {
        NSHostingView(rootView: view).fittingSize.width
    }

    @Test("顶栏群胶囊：超长群名截断，不随名字无限撑宽")
    func groupHeaderTruncatesLongName() {
        let bots = (0..<3).map { Bot(id: "b\($0)", name: "成员\($0)", agentId: "codex", workspacePath: "/tmp/group-layout", avatar: "🐱") }
        let group = BotGroup(id: "g", name: Self.longName, memberIds: bots.map(\.id))
        let width = fittingWidth(GroupSessionHeader(group: group, members: bots, busyCount: 0))
        #expect(width <= DS.Control.sessionHeaderTitleMaxWidth + DS.Avatar.md + DS.Spacing.md * 2 + 40)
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
