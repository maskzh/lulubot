import Testing
import LuluBotClient
import LuluBotCore

@Suite("分享内容落到最近打开的会话")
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

    @Test("优先落到分享面板点选的会话，其次最近打开的会话")
    @MainActor
    func prefersPreferredThenLastOpened() {
        let b1 = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "")
        let b2 = Bot(id: "b2", name: "B2", agentId: "codex", workspacePath: "")
        let t1 = BotThread(id: "b1", botId: "b1", title: "B1", kind: .default)
        let t2 = BotThread(id: "b2", botId: "b2", title: "B2", kind: .default)
        let mirror = makeMirror(bots: [b1, b2], threads: [t1, t2])

        #expect(ShareTargetResolver.resolve(preferredId: "b2", lastOpenedId: "b1", in: mirror)?.id == "b2")
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "b2", in: mirror)?.id == "b2")
    }

    @Test("最近会话不存在或为空时落到首个长期 Bot 主会话，无会话返回 nil")
    @MainActor
    func fallsBackToFirstBotOrNilWhenEmpty() {
        let b1 = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "")
        let b2 = Bot(id: "b2", name: "B2", agentId: "codex", workspacePath: "")
        let t1 = BotThread(id: "b1", botId: "b1", title: "B1", kind: .default)
        let t2 = BotThread(id: "b2", botId: "b2", title: "B2", kind: .default)
        let mirror = makeMirror(bots: [b1, b2], threads: [t1, t2])

        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "gone", in: mirror)?.id == "b1")
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: nil, in: mirror)?.id == "b1")
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: "b1", in: EngineMirror()) == nil)
    }

    @Test("最近打开为活跃项目会话时应落回该项目会话")
    @MainActor
    func resolvesActiveProjectThreadAsLastOpened() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let project = Project(id: "prj-1", name: "测试项目", leadBotId: lulu.id, status: .active)
        let mainThread = BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default)
        let projectThread = BotThread(id: "thread-prj", botId: lulu.id, projectId: project.id, title: "项目会话A", kind: .user)
        let mirror = makeMirror(bots: [lulu], threads: [mainThread, projectThread], projects: [project])

        let resolved = ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: projectThread.id, in: mirror)
        #expect(resolved?.id == projectThread.id)
    }

    @Test("最近打开为单聊非主会话时应落回该子会话")
    @MainActor
    func resolvesSubThreadAsLastOpened() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let mainThread = BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default)
        let subThread = BotThread(id: "thread-sub", botId: lulu.id, title: "子会话", kind: .user)
        let mirror = makeMirror(bots: [lulu], threads: [mainThread, subThread])

        let resolved = ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: subThread.id, in: mirror)
        #expect(resolved?.id == subThread.id)
    }

    @Test("已关闭或已归档项目会话不可作为分享目标，应安全回退到长期 Bot 主会话")
    @MainActor
    func skipsClosedAndArchivedProjectThreads() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let archivedProject = Project(id: "prj-arch", name: "旧项目", leadBotId: lulu.id, status: .archived)
        let activeProject = Project(id: "prj-act", name: "新项目", leadBotId: lulu.id, status: .active)
        let mainThread = BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default)
        let archivedThread = BotThread(id: "thread-arch", botId: lulu.id, projectId: archivedProject.id, title: "归档会话", kind: .user)
        let closedThread = BotThread(id: "thread-closed", botId: lulu.id, projectId: activeProject.id, title: "已完成会话", kind: .user, status: .closed)
        let mirror = makeMirror(
            bots: [lulu],
            threads: [mainThread, archivedThread],
            projects: [archivedProject, activeProject]
        )
        mirror.recordClosedThread(closedThread, projectId: activeProject.id)

        #expect(ShareTargetResolver.resolve(preferredId: archivedThread.id, lastOpenedId: nil, in: mirror)?.id == mainThread.id)
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: archivedThread.id, in: mirror)?.id == mainThread.id)
        #expect(ShareTargetResolver.resolve(preferredId: closedThread.id, lastOpenedId: nil, in: mirror)?.id == mainThread.id)
        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: closedThread.id, in: mirror)?.id == mainThread.id)
    }

    @Test("无长期 Bot 时回退到首个可运行项目会话")
    @MainActor
    func fallsBackToRunnableProjectThreadWhenNoLongTermBots() {
        let roleBot = Bot(id: "bot-role", name: "项目角色", agentId: "codex", workspacePath: "", projectId: "prj-1")
        let project = Project(id: "prj-1", name: "测试项目", leadBotId: roleBot.id, status: .active)
        let projectThread = BotThread(id: "thread-prj", botId: roleBot.id, projectId: project.id, title: "项目会话", kind: .user)
        let mirror = makeMirror(bots: [roleBot], threads: [projectThread], projects: [project])

        #expect(ShareTargetResolver.resolve(preferredId: nil, lastOpenedId: nil, in: mirror)?.id == projectThread.id)
    }
}

@Suite("分享推荐捐献范围与过期键回收")
struct ShareDonationPolicyTests {
    @Test("仅全局长期 Bot 的默认主会话允许捐献")
    func eligibilityFiltersToLongTermDefaultSessions() {
        let lulu = Bot(id: "bot-lulu", name: "Lulu", agentId: "codex", workspacePath: "")
        let roleBot = Bot(id: "bot-role", name: "项目角色", agentId: "codex", workspacePath: "", projectId: "prj-1")

        let main = ChatTarget(bot: lulu, thread: BotThread(id: lulu.id, botId: lulu.id, title: "Lulu", kind: .default))
        let sub = ChatTarget(bot: lulu, thread: BotThread(id: "t-sub", botId: lulu.id, title: "子会话", kind: .user))
        let project = ChatTarget(bot: lulu, thread: BotThread(id: "t-prj", botId: lulu.id, projectId: "prj-1", title: "项目会话", kind: .user))
        let schedule = ChatTarget(bot: lulu, thread: BotThread(id: "t-sched", botId: lulu.id, title: "定时", kind: .schedule))
        let roleDefault = ChatTarget(bot: roleBot, thread: BotThread(id: roleBot.id, botId: roleBot.id, title: "角色", kind: .default))

        #expect(ShareDonationPolicy.isEligible(main))
        #expect(!ShareDonationPolicy.isEligible(sub))
        #expect(!ShareDonationPolicy.isEligible(project))
        #expect(!ShareDonationPolicy.isEligible(schedule))
        #expect(!ShareDonationPolicy.isEligible(roleDefault))
    }

    @Test("回收已加载和已移除服务器的脏捐献键，保留未加载活跃服务器的记录")
    func reconcilesLeakedAndRemovedKeysWhilePreservingUnloadedServers() {
        let result = ShareDonationPolicy.reconcile(
            existingShortcutKeys: ["srv-a|bot-1", "srv-a|bot-deleted", "srv-b|bot-b1"],
            donatedMessages: [
                "srv-a|bot-1": "task-1",
                "srv-a|thread-proj": "task-2",
                "srv-a|thread-sub": "task-3",
                "srv-b|bot-b1": "task-4",
                "srv-removed|bot-old": "task-5"
            ],
            validKeys: ["srv-a|bot-1", "srv-b|bot-b1"],
            activeServerIds: ["srv-a", "srv-b"],
            loadedServerIds: ["srv-a"]
        )

        #expect(result.forgetKeys == [
            "srv-a|bot-deleted",
            "srv-a|thread-proj",
            "srv-a|thread-sub",
            "srv-removed|bot-old"
        ])
        #expect(result.prunedDonated == [
            "srv-a|bot-1": "task-1",
            "srv-b|bot-b1": "task-4"
        ])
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
