import Foundation
import Testing
@testable import LuluBotCore

@Suite("菜单栏会话与项目的工作状态标记及跨进程协议")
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

    @Test("项目状态标记：有等你确认优先标待处理，否则有工作中标工作中，其余不显示")
    func projectActivityText() {
        typealias Item = MenuBarIPC.ProjectItem
        #expect(Item.activityText(hasWaitingConfirmation: true, workingCount: 2) == L("待处理", "Needs Action"))
        #expect(Item.activityText(hasWaitingConfirmation: true, workingCount: 0) == L("待处理", "Needs Action"))
        #expect(Item.activityText(hasWaitingConfirmation: false, workingCount: 1) == L("工作中", "Working"))
        #expect(Item.activityText(hasWaitingConfirmation: false, workingCount: 0) == nil)
    }

    @Test("项目条目与状态载荷编解码往返")
    func projectItemAndPayloadRoundTrip() throws {
        let project = MenuBarIPC.ProjectItem(
            id: "prj-1",
            serverId: "remote:8420",
            name: "龙虾",
            unreadCount: 3,
            activity: L("待处理", "Needs Action")
        )
        let payload = MenuBarIPC.StatePayload(
            hasActiveTasks: true,
            totalUnread: 3,
            conversations: [MenuBarIPC.ConversationItem(id: "bot-1", serverId: "local", name: "Lulu", unreadCount: 1)],
            projects: [project],
            language: .english,
            quickEntryHotKey: nil,
            openTarget: .standaloneWindow
        )
        let encoded = try #require(MenuBarIPC.encodeState(payload))
        let decoded = try #require(MenuBarIPC.decodeState(from: encoded))
        #expect(decoded == payload)
        #expect(decoded.projects == [project])
        #expect(decoded.openTarget == .standaloneWindow)
    }

    @Test("旧版状态载荷缺少 projects 字段时仍能解码为空数组")
    func legacyPayloadWithoutProjectsDecodes() throws {
        // 旧版主应用不发送 projects 字段，也不带 quickEntryHotKey 与 openTarget
        let legacy = #"{"conversations":[],"hasActiveTasks":false,"language":"en","totalUnread":0}"#
        let decoded = try #require(MenuBarIPC.decodeState(from: legacy))
        #expect(decoded.projects.isEmpty)
        #expect(decoded.hasActiveTasks == false)
        #expect(decoded.totalUnread == 0)
        #expect(decoded.language == .english)
        #expect(decoded.quickEntryHotKey == nil)
        #expect(decoded.openTarget == .mainWindow)
    }

    @Test("打开项目动作负载往返，非法负载返回 nil")
    func openProjectActionRoundTrip() {
        let action = MenuBarIPC.Action.openProject(serverId: "local", id: "prj-1")
        #expect(action.rawPayload == "open-project:local|prj-1")
        #expect(MenuBarIPC.Action(rawPayload: action.rawPayload) == action)
        #expect(MenuBarIPC.Action(rawPayload: "open-project:local|") == nil)
        #expect(MenuBarIPC.Action(rawPayload: "open-project:|prj-1") == nil)
        #expect(MenuBarIPC.Action(rawPayload: "open-project:local") == nil)
        // 既有会话动作不受影响
        let conversation = MenuBarIPC.Action.openConversation(serverId: "local", id: "bot-1")
        #expect(MenuBarIPC.Action(rawPayload: conversation.rawPayload) == conversation)
    }

    @Test("顶部工作点纳入项目活跃状态，保留旧签名兼容")
    func hasActiveWorkIncludesProjects() {
        let idleConversation = MenuBarIPC.ConversationItem(id: "b1", name: "Lulu", unreadCount: 0)
        let idleProject = MenuBarIPC.ProjectItem(id: "p1", name: "项目", unreadCount: 0)
        let workingProject = MenuBarIPC.ProjectItem(id: "p2", name: "项目", unreadCount: 0, activity: L("工作中", "Working"))
        let blockedProject = MenuBarIPC.ProjectItem(id: "p3", name: "项目", unreadCount: 0, activity: L("待处理", "Needs Action"))
        #expect(!MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleConversation], projects: [idleProject]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleConversation], projects: [workingProject]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleConversation], projects: [blockedProject]))
        #expect(!MenuBarIPC.hasActiveWork(activeTaskCount: 0, conversations: [idleConversation]))
        #expect(MenuBarIPC.hasActiveWork(activeTaskCount: 1, conversations: [idleConversation], projects: [idleProject]))
    }
}
