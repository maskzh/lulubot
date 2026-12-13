import Testing
@testable import LuluBotCore

@Suite("菜单栏会话的工作状态副标题")
struct MenuBarActivityTests {
    private func status(_ state: BotRuntimeState, _ message: String? = nil) -> BotRuntimeStatus {
        var status = BotRuntimeStatus.offline
        status.state = state
        status.message = message
        return status
    }

    @Test("工作中带上当前动作，等待确认单独标出，空闲与离线不显示")
    func activityText() {
        typealias Item = MenuBarIPC.ConversationItem
        #expect(Item.activityText(for: status(.working, "执行 git push")) == "\(BotRuntimeState.working.title) · 执行 git push")
        #expect(Item.activityText(for: status(.working, "  ")) == BotRuntimeState.working.title)
        #expect(Item.activityText(for: status(.blocked, "Allow?")) == BotRuntimeState.blocked.title)
        #expect(Item.activityText(for: status(.idle, "done")) == nil)
        #expect(Item.activityText(for: status(.offline)) == nil)
        // 只取首行，超长截断
        #expect(Item.activityText(for: status(.working, "第一行\n第二行")) == "\(BotRuntimeState.working.title) · 第一行")
        let long = String(repeating: "字", count: Item.activityMessageLimit + 5)
        #expect(Item.activityText(for: status(.working, long)) == "\(BotRuntimeState.working.title) · \(String(repeating: "字", count: Item.activityMessageLimit))…")
    }
}
