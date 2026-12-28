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
        #expect(state.projectHome == nil)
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

    @Test("进入项目主页：项目入口记住主页，对话入口记忆不变")
    func openProjectHomeKeepsChatMemory() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.openProjectHome(local)
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .home(local))
        #expect(state.destination == .projectHome(local))
        #expect(state.projectHome == local)
        #expect(state.activeProjectHome == local)
        #expect(state.activeConversationRef == nil)
        #expect(state.lastChatRef == chat)
    }

    @Test("项目内会话绑定所属项目主页，返回时回到项目主页")
    func projectConversationReturnsToProjectHome() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        #expect(state.destination == .conversation)
        #expect(state.activeConversationRef == projectChat)
        #expect(state.activeProjectHome == local)
        #expect(state.projectHome == nil)
        // 对话入口记忆保持不变
        #expect(state.lastChatRef == chat)

        state.backToProjectHome()
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .home(local))
        #expect(state.destination == .projectHome(local))
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == local)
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

        state.backToProjectHome()
        state.openArtifacts()
        state.selectSection(.projects)
        #expect(state.destination == .projectHome(local))
        #expect(state.projectsLocation == .home(local))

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

    @Test("跨项目切换会话会替换项目位点")
    func crossProjectSwitch() {
        var state = MainNavigationState()
        state.selectConversation(projectChat, projectId: "prj-a")
        state.selectConversation(projectChat2, projectId: "prj-b")
        #expect(state.projectsLocation == .conversation(projectChat2, project: otherProject))
        #expect(state.activeConversationRef == projectChat2)
        #expect(state.activeProjectHome == otherProject)

        state.openProjectHome(local)
        #expect(state.projectsLocation == .home(local))
        #expect(state.activeProjectHome == local)
    }

    @Test("项目内会话失效时回退到所属项目主页")
    func fallbackProjectConversationToHome() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        state.fallbackConversation()
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .home(local))
        #expect(state.destination == .projectHome(local))
        #expect(state.activeProjectHome == local)
        #expect(state.lastChatRef == chat)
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
        state.openProjectHome(local)
        state.removeProject(serverId: "local", projectId: "prj-b")
        #expect(state.projectsLocation == .home(local))

        state.removeProject(serverId: "remote")
        #expect(state.projectsLocation == .home(local))

        state.removeProject(serverId: "local", projectId: "prj-a")
        #expect(state.projectsLocation == .empty)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeProjectHome == nil)

        state.selectConversation(projectChat, projectId: "prj-a")
        state.removeProject(serverId: "local", projectId: "prj-b")
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        state.removeProject(serverId: "local", projectId: "prj-a")
        #expect(state.projectsLocation == .empty)
    }

    @Test("项目不再存在时按所属项目校验清理主页或项目内会话")
    func removeMissingProject() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.removeMissingProject(serverId: "remote") { _ in false }
        #expect(state.projectsLocation == .home(local))
        state.removeMissingProject(serverId: "local") { _ in true }
        #expect(state.projectsLocation == .home(local))
        state.removeMissingProject(serverId: "local") { _ in false }
        #expect(state.projectsLocation == .empty)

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
        state.openProjectHome(local)
        state.removeServer("remote")
        #expect(state.lastChatRef == chat)
        #expect(state.projectsLocation == .home(local))

        state.removeServer("local")
        #expect(state.lastChatRef == nil)
        #expect(state.projectsLocation == .empty)

        state.openProjectHome(remote)
        state.selectConversation(ConversationRef(serverId: "remote", conversationId: "t-r"), projectId: "prj-a")
        state.removeServer("remote")
        #expect(state.lastChatRef == nil)
        #expect(state.projectsLocation == .empty)
    }

    @Test("项目入口为空时目的地按对话处理但无绑定会话，非对话目的地不回退首会话")
    func emptyProjectsDestinationAndResolution() {
        var state = MainNavigationState(section: .projects)
        #expect(state.destination == .projectsEmpty)
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == nil)

        state.selectSection(.artifacts)
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == nil)
        #expect(state.resolveConversationRef(selected: "gone", isAvailable: { _ in false }, fallback: { "fallback" }) == nil)

        state.openProjectHome(local)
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

    @Test("切回项目入口时项目会话已失效则退回所属项目主页")
    func unavailableProjectConversationReturnsToProjectHome() {
        var state = MainNavigationState()
        state.selectConversation(chat, projectId: nil)
        state.selectConversation(projectChat, projectId: "prj-a")
        state.selectSection(.chats)

        // 会话仍可用：不改变项目位点
        state.selectSection(.projects)
        state.fallbackUnavailableProjectConversation(isAvailable: { $0 == projectChat })
        #expect(state.projectsLocation == .conversation(projectChat, project: local))
        #expect(state.destination == .conversation)

        // 会话后台失效：退回项目主页，不回退私聊
        state.fallbackUnavailableProjectConversation(isAvailable: { _ in false })
        #expect(state.section == .projects)
        #expect(state.projectsLocation == .home(local))
        #expect(state.destination == .projectHome(local))
        #expect(state.activeConversationRef == nil)
        #expect(state.activeProjectHome == local)
        #expect(state.lastChatRef == chat)

        // 已停留在项目主页时保持不变
        state.fallbackUnavailableProjectConversation(isAvailable: { _ in false })
        #expect(state.projectsLocation == .home(local))
    }
}
