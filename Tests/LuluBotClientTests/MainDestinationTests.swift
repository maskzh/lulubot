import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@Suite("主区导航状态机：三入口记忆位点与清理边界")
struct MainDestinationTests {
    private let local = ProjectHomeRef(serverId: "local", projectId: "prj-a")
    private let otherProject = ProjectHomeRef(serverId: "local", projectId: "prj-b")
    private let remote = ProjectHomeRef(serverId: "remote", projectId: "prj-a")
    private let chat = ConversationRef(serverId: "local", conversationId: "chat-1")
    private let chat2 = ConversationRef(serverId: "local", conversationId: "chat-2")
    private let projectChat = ConversationRef(serverId: "local", conversationId: "t-1")
    private let projectChat2 = ConversationRef(serverId: "local", conversationId: "t-2")

    @Test("初始停留在对话入口，无会话与项目记忆")
    func initialState() {
        let state = MainNavigationState()
        #expect(state.section == .chats)
        #expect(state.lastChatRef == nil)
        #expect(state.projectsLocation == .empty)
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == nil)
    }

    @Test("选中私聊进入对话入口并更新最近会话记忆")
    func selectChat() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        #expect(state.section == .chats)
        #expect(state.lastChatRef == chat)
        #expect(state.projectsLocation == .empty)
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == chat)
        #expect(state.activeProjectHome == nil)
    }

    @Test("选定项目但暂无会话：项目入口记住项目并显示项目空态，对话入口记忆不变")
    func openProjectKeepsChatMemory() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.openProject(local)
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .project(local))
        #expect(state.projectsLocation.project == local)
        #expect(state.projectsLocation.conversationRef == nil)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeProjectHome == local)
        #expect(state.activeConversationRef == nil)
        #expect(state.lastChatRef == chat)
    }

    @Test("项目内会话绑定所属项目，项目上下文持续有效")
    func projectConversationBindsProject() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == projectChat)
        #expect(state.activeProjectHome == local)
        // 对话入口记忆保持不变
        #expect(state.lastChatRef == chat)
    }

    @Test("项目内会话失效时优先顺延同项目下一条开放会话，无会话时停留在项目空态")
    func fallbackProjectConversationStaysInProject() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")

        state.fallbackProjectConversation(to: projectChat2)
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .conversation(projectChat2, project: local))
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == projectChat2)
        #expect(state.activeProjectHome == local)
        #expect(state.lastChatRef == chat)

        state.fallbackProjectConversation(to: nil)
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .project(local))
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == local)
        #expect(state.lastChatRef == chat)

        // 已处于项目空态或私聊入口时顺延无副作用
        state.fallbackProjectConversation(to: projectChat)
        #expect(state.projectsLocation == .project(local))
        state.selectConversation(chat, projectId: nil)
        state.fallbackProjectConversation(to: projectChat)
        #expect(state.section == .chats)
        #expect(state.lastChatRef == chat)
    }

    @Test("切到制品页再切回对话 / 项目入口，各自保留原停留位置")
    func sectionSwitchingRestoresMemories() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        state.openArtifacts()
        #expect(state.section == .artifacts)
        #expect(state.destination == .artifacts)
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == nil)
        #expect(state.lastChatRef == chat)
        #expect(state.projectsLocation == .conversation(projectChat, project: local))

        state.selectSection(.chats)
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == chat)
        #expect(state.activeProjectHome == nil)

        state.selectSection(.projects)
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == projectChat)
        #expect(state.activeProjectHome == local)

        state.fallbackProjectConversation(to: nil)
        state.openArtifacts()
        state.selectSection(.projects)
        #expect(state.destination == .projectsEmpty)
        #expect(state.projectsLocation == .project(local))

        state.selectSection(.chats)
        #expect(state.activeConversationRef == chat)
    }

    @Test("在项目内切到私聊：进入对话入口，项目入口仍保留项目会话")
    func selectingChatFromProjectKeepsProjectMemory() {
        var state = MainNavigationState()
        state.selectConversation(projectChat, projectId: "prj-a")
        state.selectConversation(chat2, projectId: nil)
        #expect(state.section == .chats)
        #expect(state.lastChatRef == chat2)
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        #expect(state.activeConversationRef == chat2)
        #expect(state.activeProjectHome == nil)

        state.selectSection(.projects)
        #expect(state.activeConversationRef == projectChat)
        #expect(state.activeProjectHome == local)
    }

    @Test("跨项目切换会话与切换选定项目会替换项目位点")
    func crossProjectSwitch() {
        var state = MainNavigationState()
        state.selectConversation(projectChat, projectId: "prj-a")
        state.selectConversation(projectChat2, projectId: "prj-b")
        #expect(state.projectsLocation == .conversation(projectChat2, project: otherProject))
        #expect(state.activeConversationRef == projectChat2)
        #expect(state.activeProjectHome == otherProject)

        state.openProject(local)
        #expect(state.projectsLocation == .project(local))
        #expect(state.activeProjectHome == local)
        #expect(state.activeConversationRef == nil)

        state.openProjectConversation(projectChat, project: otherProject)
        #expect(state.projectsLocation == .conversation(projectChat, project: otherProject))
        #expect(state.activeConversationRef == projectChat)
    }

    @Test("对话入口失效会话顺延到首项，不影响项目记忆位点")
    func fallbackChatToFirst() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        state.selectSection(.chats)
        state.fallbackConversation(to: chat2)
        #expect(state.lastChatRef == chat2)
        #expect(state.activeConversationRef == chat2)
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
    }

    @Test("删除项目时只清理命中项目的位点，不影响其他项目")
    func removeProject() {
        var state = MainNavigationState()
        state.openProject(local)
        state.removeProject(serverId: "local", projectId: "prj-b")
        #expect(state.projectsLocation == .project(local))

        state.removeProject(serverId: "remote")
        #expect(state.projectsLocation == .project(local))

        state.removeProject(serverId: "local", projectId: "prj-a")
        #expect(state.projectsLocation == .empty)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeProjectHome == nil)

        state.selectConversation(projectChat, projectId: "prj-a")
        state.removeProject(serverId: "local", projectId: "prj-b")
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        state.removeProject(serverId: "local", projectId: "prj-a")
        #expect(state.projectsLocation == .empty)

        state.selectConversation(projectChat, projectId: "prj-a")
        state.removeProject(serverId: "local")
        #expect(state.projectsLocation == .empty)
    }

    @Test("项目不再存在时按所属项目校验清理项目空态与项目内会话")
    func removeMissingProject() {
        var state = MainNavigationState()
        state.openProject(local)
        state.removeMissingProject(serverId: "remote") { _ in false }
        #expect(state.projectsLocation == .project(local))
        state.removeMissingProject(serverId: "local") { _ in true }
        #expect(state.projectsLocation == .project(local))
        state.removeMissingProject(serverId: "local") { _ in false }
        #expect(state.projectsLocation == .empty)
        #expect(state.activeProjectHome == nil)

        state.selectConversation(projectChat, projectId: "prj-a")
        state.removeMissingProject(serverId: "local") { projectId in projectId != "prj-a" }
        #expect(state.projectsLocation == .empty)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeProjectHome == nil)
    }

    @Test("移除服务器清理该服务器的对话记忆与项目位点，不影响其他服务器")
    func removeServer() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.openProject(local)
        state.removeServer("remote")
        #expect(state.lastChatRef == chat)
        #expect(state.projectsLocation == .project(local))

        state.removeServer("local")
        #expect(state.lastChatRef == nil)
        #expect(state.projectsLocation == .empty)

        state.openProject(remote)
        state.selectConversation(ConversationRef(serverId: "remote", conversationId: "t-r"), projectId: "prj-a")
        state.removeServer("remote")
        #expect(state.lastChatRef == nil)
        #expect(state.projectsLocation == .empty)
    }

    @Test("项目入口为空或项目空态时目的地按空态处理，非对话目的地不回退首会话")
    func emptyProjectsDestinationAndResolution() {
        var state = MainNavigationState(section: .projects)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == nil)

        state.selectSection(.artifacts)
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == nil)
        #expect(state.resolveConversationRef(selected: "gone", isAvailable: { _ in false }, fallback: { "fallback" }) == nil)

        state.openProject(local)
        #expect(state.destination == .projectsEmpty)
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == nil)

        state.selectConversation(projectChat, projectId: "prj-a")
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == "s1")
        var fallbackCalled = false
        let gone = state.resolveConversationRef(selected: "gone", isAvailable: { _ in false }, fallback: {
            fallbackCalled = true
            return "fallback"
        })
        #expect(gone == nil)
        #expect(!fallbackCalled)
        #expect(state.resolveConversationRef(
            selected: "gone",
            effectiveDestination: .conversation,
            isAvailable: { _ in false },
            fallback: { "fallback" }
        ) == nil)
    }

    @Test("项目入口下项目会话后台失效时绝不回退到私聊首会话")
    func projectConversationNeverFallsBackToChat() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")

        var fallbackCalled = false
        let resolved = state.resolveConversationRef(
            selected: projectChat,
            isAvailable: { _ in false },
            fallback: {
                fallbackCalled = true
                return chat
            }
        )
        #expect(resolved == nil)
        #expect(!fallbackCalled)

        // 即使显式传入对话目的地覆盖，项目入口仍不回退私聊
        let overridden = state.resolveConversationRef(
            selected: projectChat,
            effectiveDestination: .conversation,
            isAvailable: { _ in false },
            fallback: { chat }
        )
        #expect(overridden == nil)

        // 对话入口失效仍回退首项
        state.selectSection(.chats)
        let chatResolved = state.resolveConversationRef(
            selected: chat,
            isAvailable: { _ in false },
            fallback: { chat2 }
        )
        #expect(chatResolved == chat2)
    }
}
