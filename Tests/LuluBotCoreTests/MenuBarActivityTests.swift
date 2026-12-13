import Testing
@testable import LuluBotCore

@Suite("菜单栏会话的工作状态标记")
struct MenuBarActivityTests {
    private func status(_ state: BotRuntimeState, _ message: String? = nil) -> BotRuntimeStatus {
        var status = BotRuntimeStatus.offline
        status.state = state
        status.message = message
        return status
    }

    @Test("只标工作中与待处理，不带当前动作；空闲与离线不显示")
    func activityText() {
        typealias Item = MenuBarIPC.ConversationItem
        #expect(Item.activityText(for: status(.working, "执行 git push")) == L("工作中", "Working"))
        #expect(Item.activityText(for: status(.blocked, "Allow?")) == L("待处理", "Needs Action"))
        #expect(Item.activityText(for: status(.idle, "done")) == nil)
        #expect(Item.activityText(for: status(.running)) == nil)
        #expect(Item.activityText(for: status(.offline)) == nil)
    }
}
