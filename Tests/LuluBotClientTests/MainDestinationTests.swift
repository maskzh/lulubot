import Testing
@testable import LuluBotClient
@testable import LuluBotCore

@Suite("主区目的地 MainDestination：切换与清理边界")
struct MainDestinationTests {
    private let local = ProjectHomeRef(serverId: "local", projectId: "prj-a")
    private let otherProject = ProjectHomeRef(serverId: "local", projectId: "prj-b")
    private let remote = ProjectHomeRef(serverId: "remote", projectId: "prj-a")

    @Test("初始停留在对话目的地")
    func initialState() {
        let state = MainNavigationState()
        #expect(state.destination == .conversation)
        #expect(state.projectHome == nil)
        #expect(state.projectHomeOrContext == nil)
    }

    @Test("进入项目主页后目的地与项目上下文一致")
    func openProjectHome() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        #expect(state.destination == .projectHome(local))
        #expect(state.projectHome == local)
        #expect(state.projectHomeOrContext == local)
    }

    @Test("从项目主页进入同项目话题：保留返回上下文")
    func selectSameProjectKeepsContext() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "thread-1", projectId: "prj-a")
        #expect(state.destination == .conversation)
        #expect(state.projectHome == nil)
        #expect(state.projectHomeOrContext == local)
    }

    @Test("对话中切到别的项目 / 别的服务器 / 无项目话题：清空上下文")
    func selectOtherProjectClearsContext() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")

        state.selectConversation(serverId: "local", conversationId: "t2", projectId: "prj-b")
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)

        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.selectConversation(serverId: "remote", conversationId: "t1", projectId: "prj-a")
        #expect(state.projectHomeOrContext == nil)

        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.selectConversation(serverId: "local", conversationId: "t2", projectId: nil)
        #expect(state.projectHomeOrContext == nil)
    }

    @Test("对话中反复选同项目话题仍保留返回上下文")
    func repeatedSameProjectSelection() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == local)
    }

    @Test("自动顺延选中项退出项目主页但保留上下文")
    func fallbackConversation() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.fallbackConversation()
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == local)
    }

    @Test("重新进入另一个项目主页会替换目的地并清空旧上下文")
    func openAnotherProjectHome() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.openProjectHome(otherProject)
        #expect(state.destination == .projectHome(otherProject))
        #expect(state.projectHomeOrContext == otherProject)
    }

    @Test("项目被删除时只清理对应服务器的对应项目")
    func removeMissingProject() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.removeMissingProject(serverId: "local") { _ in false }
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)

        state.openProjectHome(local)
        state.removeMissingProject(serverId: "remote") { _ in false }
        #expect(state.destination == .projectHome(local))

        state.openProjectHome(local)
        state.removeMissingProject(serverId: "local") { _ in true }
        #expect(state.destination == .projectHome(local))
    }

    @Test("对话返回上下文指向被删除项目时单独清理")
    func removeMissingContextOnly() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.removeMissingProject(serverId: "local") { _ in false }
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)
    }

    @Test("移除服务器清理该服务器的目的地与上下文，不影响其他服务器")
    func removeServer() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.removeServer("remote")
        #expect(state.destination == .projectHome(local))

        state.openProjectHome(local)
        state.removeServer("local")
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)

        state.openProjectHome(remote)
        state.selectConversation(serverId: "remote", conversationId: "t1", projectId: "prj-a")
        state.removeServer("remote")
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)
    }

    @Test("进入制品页目的地为 artifacts 且清空项目上下文，选中会话可回到对话")
    func openArtifacts() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.openArtifacts()
        #expect(state.destination == .artifacts)
        #expect(state.projectHome == nil)
        #expect(state.projectHomeOrContext == nil)

        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        #expect(state.destination == .conversation)
        #expect(state.projectHomeOrContext == nil)
    }

    @Test("非对话目的地（项目主页 / 制品页）不回退首会话，selectedConversationRef 必须为 nil")
    func nonConversationDestinationResolvesNil() {
        var state = MainNavigationState()
        state.openArtifacts()
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == nil)
        #expect(state.resolveConversationRef(selected: "gone", isAvailable: { _ in false }, fallback: { "fallback" }) == nil)

        state.openProjectHome(local)
        #expect(state.resolveConversationRef(selected: "s1", isAvailable: { _ in true }, fallback: { "fallback" }) == nil)
        #expect(state.resolveConversationRef(selected: "gone", isAvailable: { _ in false }, fallback: { "fallback" }) == nil)

        // 生效目的地为对话（如项目已删除回退）时：有效选中保留，失效选中回退首项
        #expect(state.resolveConversationRef(
            selected: "gone",
            effectiveDestination: .conversation,
            isAvailable: { _ in false },
            fallback: { "fallback" }
        ) == "fallback")
        #expect(state.resolveConversationRef(
            selected: "s1",
            effectiveDestination: .conversation,
            isAvailable: { _ in true },
            fallback: { "fallback" }
        ) == "s1")
    }

    @Test("从项目主页进入制品页会清空项目上下文")
    func artifactsClearsProjectContext() {
        var state = MainNavigationState()
        state.openProjectHome(local)
        state.selectConversation(serverId: "local", conversationId: "t1", projectId: "prj-a")
        state.openArtifacts()
        #expect(state.destination == .artifacts)
        #expect(state.projectHomeOrContext == nil)
    }
}
