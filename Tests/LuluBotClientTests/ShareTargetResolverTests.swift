import Testing
import LuluBotClient
import LuluBotCore

@Suite("分享内容目标会话解析")
struct ShareTargetResolverTests {
    @MainActor
    private func makeMirror(
        bots: [Bot],
        threads: [BotThread],
        projects: [Project] = []
    ) -> EngineMirror {
        let mirror = EngineMirror()
        mirror.apply(.bots(bots))
        mirror.apply(.projects(projects))
        mirror.apply(.threadsSnapshot(threads))
        return mirror
    }

    private func resolvedId(_ result: ShareTargetResolution) -> String? {
        guard case .target(let target) = result else { return nil }
        return target.id
    }

    @Test("仅全局长期 Bot 的默认主会话允许参与系统分享推荐")
    func suggestionEligibility() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let roleBot = Bot(id: "bot-role", name: "项目角色", agentId: "codex", workspacePath: "", projectId: "prj-1")

        #expect(ShareTargetResolver.isShareSuggestionEligible(ChatTarget(bot: lulu, thread: BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default))))
        #expect(!ShareTargetResolver.isShareSuggestionEligible(ChatTarget(bot: lulu, thread: BotThread(id: "t-sub", botId: lulu.id, title: "子会话", kind: .user))))
        #expect(!ShareTargetResolver.isShareSuggestionEligible(ChatTarget(bot: lulu, thread: BotThread(id: "t-prj", botId: lulu.id, projectId: "prj-1", title: "项目会话", kind: .user))))
        #expect(!ShareTargetResolver.isShareSuggestionEligible(ChatTarget(bot: lulu, thread: BotThread(id: "t-sched", botId: lulu.id, title: "定时", kind: .schedule))))
        #expect(!ShareTargetResolver.isShareSuggestionEligible(ChatTarget(bot: roleBot, thread: BotThread(id: roleBot.id, botId: roleBot.id, title: "角色", kind: .default))))
    }

    @Test("优先落到顶部点选的长期 Bot 主会话，其次最近打开的会话")
    @MainActor
    func prefersPreferredThenLastOpened() {
        let b1 = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "")
        let b2 = Bot(id: "b2", name: "B2", agentId: "codex", workspacePath: "")
        let mirror = makeMirror(
            bots: [b1, b2],
            threads: [
                BotThread(id: "b1", botId: "b1", title: "B1", kind: .default),
                BotThread(id: "b2", botId: "b2", title: "B2", kind: .default)
            ]
        )

        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: "b2", lastOpenedId: "b1", in: mirror)) == "b2")
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "b2", in: mirror)) == "b2")
    }

    @Test("普通分享在最近会话为活跃项目会话或单聊子会话时落回原会话；失效或为空时回退长期 Bot")
    @MainActor
    func ordinaryShareRoutingAndFallback() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let activeProject = Project(id: "prj-act", name: "活跃项目", leadBotId: lulu.id, status: .active)
        let archivedProject = Project(id: "prj-arch", name: "归档项目", leadBotId: lulu.id, status: .archived)
        let mainThread = BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default)
        let subThread = BotThread(id: "thread-sub", botId: lulu.id, title: "子会话", kind: .user)
        let activePrjThread = BotThread(id: "thread-act", botId: lulu.id, projectId: activeProject.id, title: "项目会话", kind: .user)
        let archivedPrjThread = BotThread(id: "thread-arch", botId: lulu.id, projectId: archivedProject.id, title: "归档会话", kind: .user)
        let closedPrjThread = BotThread(id: "thread-closed", botId: lulu.id, projectId: activeProject.id, title: "已关闭会话", kind: .user, status: .closed)
        let mirror = makeMirror(
            bots: [lulu],
            threads: [mainThread, subThread, activePrjThread, archivedPrjThread],
            projects: [activeProject, archivedProject]
        )
        mirror.applyClosedThreads(projectId: activeProject.id, threads: [closedPrjThread])

        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: activePrjThread.id, in: mirror)) == activePrjThread.id)
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: subThread.id, in: mirror)) == subThread.id)
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: archivedPrjThread.id, in: mirror)) == mainThread.id)
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: closedPrjThread.id, in: mirror)) == mainThread.id)
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "gone", in: mirror)) == mainThread.id)
        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: nil, in: mirror)) == mainThread.id)
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "b1", in: EngineMirror()) == .noAvailableTarget)
    }

    @Test("顶部 Bot 建议指向不存在、项目或子会话 ID 时直接返回 unavailablePreferred，绝不静默串线到项目会话")
    @MainActor
    func invalidPreferredNeverFallsThroughToLastOpened() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let activeProject = Project(id: "prj-act", name: "活跃项目", leadBotId: lulu.id, status: .active)
        let mainThread = BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default)
        let subThread = BotThread(id: "thread-sub", botId: lulu.id, title: "子会话", kind: .user)
        let projectThread = BotThread(id: "thread-act", botId: lulu.id, projectId: activeProject.id, title: "项目会话", kind: .user)
        let mirror = makeMirror(
            bots: [lulu],
            threads: [mainThread, subThread, projectThread],
            projects: [activeProject]
        )

        #expect(ShareTargetResolver.resolve(preferredId: "thread-stale-missing", lastOpenedId: projectThread.id, in: mirror) == .unavailablePreferred)
        #expect(ShareTargetResolver.resolve(preferredId: projectThread.id, lastOpenedId: mainThread.id, in: mirror) == .unavailablePreferred)
        #expect(ShareTargetResolver.resolve(preferredId: subThread.id, lastOpenedId: mainThread.id, in: mirror) == .unavailablePreferred)
    }

    @Test("无长期 Bot 时普通分享回退到首个可运行项目会话")
    @MainActor
    func fallsBackToRunnableProjectThreadWhenNoLongTermBots() {
        let roleBot = Bot(id: "bot-role", name: "项目角色", agentId: "codex", workspacePath: "", projectId: "prj-1")
        let project = Project(id: "prj-1", name: "测试项目", leadBotId: roleBot.id, status: .active)
        let projectThread = BotThread(id: "thread-prj", botId: roleBot.id, projectId: project.id, title: "项目会话", kind: .user)
        let mirror = makeMirror(bots: [roleBot], threads: [projectThread], projects: [project])

        #expect(resolvedId(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: nil, in: mirror)) == projectThread.id)
    }
}

@Suite("分享意图携带的目标会话")
struct ShareIntentTargetTests {
    @Test("优先使用会话标识")
    func prefersConversationIdentifier() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: "bot-1",
            recipientIdentifiers: ["bot-2"]
        ) == "bot-1")
    }

    @Test("没有会话标识时使用第一个收件人")
    func fallsBackToFirstRecipient() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: nil,
            recipientIdentifiers: ["bot-2", "bot-3"]
        ) == "bot-2")
    }

    @Test("跳过空白标识")
    func skipsBlankValues() {
        #expect(ShareIntentTarget.conversationId(
            conversationIdentifier: "  ",
            recipientIdentifiers: ["", " bot-3 "]
        ) == "bot-3")
    }

    @Test("没有任何标识时返回 nil")
    func noTarget() {
        #expect(ShareIntentTarget.conversationId(conversationIdentifier: nil, recipientIdentifiers: []) == nil)
        #expect(ShareIntentTarget.conversationId(conversationIdentifier: "", recipientIdentifiers: [" "]) == nil)
    }
}
