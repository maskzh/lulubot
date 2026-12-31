import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("引擎状态镜像")
struct EngineMirrorTests {
    private func makeThread(
        _ id: String,
        bot: String,
        kind: ThreadKind = .user,
        lastActiveAt seconds: TimeInterval = 0
    ) -> BotThread {
        let date = Date(timeIntervalSince1970: seconds)
        return BotThread(
            id: id,
            botId: bot,
            title: id,
            kind: kind,
            lastActiveAt: date
        )
    }

    private func task(
        _ id: String,
        bot: String,
        thread: String? = nil,
        status: DispatchTaskStatus = .completed,
        at seconds: TimeInterval
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot,
            botName: bot,
            prompt: id,
            threadId: thread ?? bot,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        return task
    }

    private func target(for bot: Bot, thread: BotThread? = nil) -> ChatTarget {
        ChatTarget(bot: bot, thread: thread ?? makeThread(bot.id, bot: bot.id, kind: .default))
    }

    @Test("Bot 详情可切换的 Agent：按 server 探测到已安装的列出，并始终保留当前在用的；还没拿到探测结果时列出全部")
    func switchableAgentsKeepCurrent() {
        let mirror = EngineMirror()
        let bot = Bot(name: "W", agentId: "pi", workspacePath: "/tmp/w")
        mirror.apply(.agents([.claudeCode, .codex, .pi]))
        #expect(mirror.switchableAgents(for: bot).map(\.id) == ["claude-code", "codex", "pi"])
        mirror.apply(.installedAgents(["claude-code", "codex"]))
        #expect(mirror.switchableAgents(for: bot).map(\.id) == ["claude-code", "codex", "pi"])
        mirror.apply(.installedAgents(["codex"]))
        let codexBot = Bot(name: "C", agentId: "codex", workspacePath: "/tmp/c")
        #expect(mirror.switchableAgents(for: codexBot).map(\.id) == ["codex"])
    }

    @Test("新建 Bot 可选的 Agent：按 server 探测到已安装的列出；旧 server 没报时退回已有 Bot 在用的")
    func creatableAgentsFollowServerInstalled() {
        let mirror = EngineMirror()
        mirror.apply(.agents([.claudeCode, .codex, .agy]))
        mirror.apply(.bots([Bot(name: "L", agentId: "agy", workspacePath: "/tmp/l")]))
        #expect(mirror.creatableAgents.map(\.id) == ["agy"])
        mirror.apply(.installedAgents(["claude-code", "agy"]))
        #expect(mirror.creatableAgents.map(\.id) == ["claude-code", "agy"])
    }

    @Test("任务按话题索引：同一 Bot 的不同话题互不干扰，组内旧的在前")
    func indexesTasksByThread() {
        let mirror = EngineMirror()
        let t1 = makeThread("a", bot: "a", kind: .default)
        let t2 = makeThread("thread-2", bot: "a")
        mirror.apply(.threads(ThreadDelta(upserted: [t1, t2], removedIds: [])))
        mirror.apply(.tasks([
            task("m3", bot: "a", thread: "a", at: 3),
            task("x1", bot: "a", thread: "thread-2", at: 2),
            task("m1", bot: "a", thread: "a", at: 1)
        ]))
        #expect(mirror.tasks(for: "a").map(\.id) == ["m1", "m3"])
        #expect(mirror.tasks(for: "thread-2").map(\.id) == ["x1"])
    }

    @Test("只追加步骤时合并进索引；相同内容与通知类事件不算变化")
    func mergesStepsAndReportsChanges() {
        let mirror = EngineMirror()
        let original = task("t1", bot: "a", status: .running, at: 1)
        #expect(mirror.apply(.tasks([original])))
        #expect(!mirror.apply(.tasks([original])))

        var stepped = original
        stepped.steps = [TaskStep(text: "读取 App.swift")]
        #expect(mirror.apply(.taskSteps(stepped)))
        #expect(mirror.tasks(for: "a").first?.steps.map(\.text) == ["读取 App.swift"])
        #expect(!mirror.apply(.toast("已触发")))
    }

    @Test("话题排序：默认话题置顶，其余按最近活跃倒序；关闭的话题从开放列表移除")
    func openThreadsSortAndClose() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default, lastActiveAt: 1)
        let older = makeThread("t-old", bot: "a", lastActiveAt: 10)
        let newer = makeThread("t-new", bot: "a", lastActiveAt: 20)
        let closed = BotThread(id: "t-closed", botId: "a", title: "closed", kind: .user, status: .closed)
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [older, def, newer, closed], removedIds: [])))
        #expect(mirror.openThreads(for: "a").map(\.id) == ["a", "t-new", "t-old"])
        #expect(mirror.openTargets(for: bot).map(\.id) == ["a", "t-new", "t-old"])
        #expect(mirror.defaultThread(for: bot)?.id == "a")
        #expect(mirror.target(for: "t-new")?.bot.id == "a")
        #expect(mirror.target(for: "t-closed") == nil)

        mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-new"])))
        #expect(mirror.openThreads(for: "a").map(\.id) == ["a", "t-old"])
    }

    @Test("Bot 忙闲由任一话题工作中 / 待处理汇总，各话题状态隔离")
    func botBusyAggregatesAcrossThreads() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let other = makeThread("thread-2", bot: "a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, other], removedIds: [])))
        mirror.apply(.threadStatuses([
            "a": BotRuntimeStatus(state: .idle),
            "thread-2": BotRuntimeStatus(state: .idle)
        ]))
        #expect(!mirror.isBotBusy(bot))
        #expect(mirror.status(of: bot).state == .idle)

        mirror.apply(.threadStatuses([
            "a": BotRuntimeStatus(state: .idle),
            "thread-2": BotRuntimeStatus(state: .working, message: "写代码")
        ]))
        #expect(mirror.isBotBusy(bot))
        #expect(mirror.status(of: bot).state == .working)
        #expect(mirror.status(ofThread: "a").state == .idle)
        #expect(mirror.status(ofThread: "thread-2").state == .working)

        mirror.apply(.tasks([task("t1", bot: "a", thread: "a", status: .running, at: 1)]))
        #expect(mirror.status(ofThread: "a").state == .working)
        #expect(mirror.isThreadBusy("a"))
    }

    @Test("置顶按话题寻址：先乐观更新所属 Bot，返回 setConversationPinned(threadId)")
    func togglePinUpdatesMirrorAndReturnsRequest() throws {
        let mirror = EngineMirror()
        mirror.apply(.bots(["a", "b"].map { Bot(id: $0, name: $0, agentId: "codex", workspacePath: "/tmp/\($0)") }))
        let defB = makeThread("b", bot: "b", kind: .default)
        let extraB = makeThread("b-2", bot: "b")
        mirror.apply(.threads(ThreadDelta(upserted: [defB, extraB], removedIds: [])))
        #expect(mirror.railIds == ["a", "b"])
        let request = try #require(mirror.togglePin("b-2"))
        #expect(mirror.isPinned("b-2"))
        guard case .setConversationPinned(let id, let pinned) = request else {
            Issue.record("预期返回 setConversationPinned 请求")
            return
        }
        #expect(id == "b-2")
        #expect(pinned == true)
        #expect(mirror.setPinned("b-2", pinned: true) == nil)
        let unpin = try #require(mirror.setPinned("b-2", pinned: false))
        guard case .setConversationPinned(let id2, let pinned2) = unpin else {
            Issue.record("预期返回 setConversationPinned 请求")
            return
        }
        #expect(id2 == "b-2")
        #expect(pinned2 == false)
        #expect(!mirror.isPinned("b-2"))
        #expect(mirror.togglePin("missing") == nil)
    }

    @Test("有进行中任务时话题与 Bot 立即显示为工作中")
    func pendingTaskShowsWorking() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def], removedIds: [])))
        mirror.apply(.threadStatuses(["a": BotRuntimeStatus(state: .idle)]))
        #expect(mirror.status(of: bot).state == .idle)
        mirror.apply(.tasks([task("t1", bot: "a", status: .running, at: 1)]))
        #expect(mirror.status(of: bot).state == .working)
    }

    @Test("关闭协作能力的 Bot 在 @ 菜单中保留为禁用态")
    func collaborationDisabledBotsAreDisabledInMentionCatalog() {
        let mirror = EngineMirror()
        let alice = Bot(id: "a", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        let bob = Bot(id: "b", name: "Bob", agentId: "codex", workspacePath: "/tmp/b")
        let solo = Bot(id: "s", name: "Solo", agentId: "codex", workspacePath: "/tmp/s")
            .togglingToolGroup(.collaboration, enabled: false)

        mirror.apply(.bots([alice, bob, solo]))
        mirror.apply(.sharedSkills(["code-review"]))

        #expect(mirror.collaborativeBots.map(\.id) == [alice.id, bob.id])

        let aliceCatalog = mirror.mentionCatalog(for: target(for: alice))
        let aliceBotItems = aliceCatalog.filter { $0.category == .bot }
        #expect(aliceBotItems.map(\.referenceName) == ["Bob", "Solo"])
        #expect(aliceBotItems.first { $0.referenceName == "Bob" }?.isDisabled == false)
        let soloFromAlice = aliceBotItems.first { $0.referenceName == "Solo" }
        #expect(soloFromAlice?.isDisabled == true)
        #expect(soloFromAlice?.disabledReason == L("未开启协作", "Collaboration disabled"))
        #expect(aliceCatalog.contains { $0.category == .skill && $0.referenceName == "code-review" })

        let soloCatalog = mirror.mentionCatalog(for: target(for: solo), botSkills: ["solo-skill"])
        let soloBotItems = soloCatalog.filter { $0.category == .bot }
        #expect(soloBotItems.map(\.referenceName) == ["Alice", "Bob"])
        #expect(soloBotItems.allSatisfy { $0.isDisabled && $0.disabledReason == L("当前 Bot 未开启协作", "Collaboration disabled for current Bot") })
        #expect(soloCatalog.contains { $0.category == .skill && $0.referenceName == "solo-skill" && !$0.isDisabled })
    }

    @Test("mentionCatalog 缓存命中并在技能、开关或 Bot 变化时自动失效")
    func mentionCatalogCacheInvalidation() {
        let mirror = EngineMirror()
        let alice = Bot(id: "alice", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        mirror.apply(.bots([alice]))
        mirror.apply(.sharedSkills(["skill-a", "skill-b"]))

        let first = mirror.mentionCatalog(for: target(for: alice))
        let second = mirror.mentionCatalog(for: target(for: alice))
        #expect(first == second)
        #expect(first.filter { $0.category == .skill }.map(\.referenceName) == ["skill-a", "skill-b"])

        mirror.apply(.sharedSkills(["skill-a", "skill-b", "skill-c"]))
        let afterSkillUpdate = mirror.mentionCatalog(for: target(for: alice))
        #expect(afterSkillUpdate.filter { $0.category == .skill }.map(\.referenceName) == ["skill-a", "skill-b", "skill-c"])

        let customSkills = mirror.mentionCatalog(for: target(for: alice), botSkills: ["custom-1"])
        #expect(customSkills.filter { $0.category == .skill }.map(\.referenceName) == ["custom-1"])

        var preferences = ClientPreferences()
        preferences.enableCalendar = false
        let afterPreferences = mirror.mentionCatalog(for: target(for: alice), preferences: preferences)
        #expect(!afterPreferences.contains { $0.referenceName == "calendar" })

        var serverSettings = ServerSettings()
        serverSettings.enableRemoteAccess = true
        #expect(mirror.apply(.serverSettings(serverSettings)))
        #expect(mirror.serverSettings == serverSettings)
        #expect(!mirror.apply(.serverSettings(serverSettings)))
    }

    @Test("新话题防抖只针对空非默认话题：忙闲与子代理不阻止新建并行话题")
    func newThreadDebounceOnlyEmptyNonDefaultThread() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let emptyThread = makeThread("a-empty", bot: "a")
        let busyThread = makeThread("a-busy", bot: "a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, emptyThread, busyThread], removedIds: [])))
        mirror.apply(.threadStatuses([
            "a": BotRuntimeStatus(state: .working),
            "a-busy": BotRuntimeStatus(state: .blocked)
        ]))
        let running = SubagentTerminalInfo(
            name: "sub-1",
            agentId: "claude-code",
            cwd: "/tmp/a",
            isLive: true,
            status: BotRuntimeStatus(state: .working)
        )
        mirror.apply(.subagents(["a-busy": [running]]))

        #expect(mirror.isThreadBusy("a"))
        #expect(mirror.isThreadBusy("a-busy"))
        #expect(mirror.hasSubagents(forThread: "a-busy"))
        // 默认话题允许继续新建；只有没有消息的非默认话题才停留不重复新建
        #expect(mirror.shouldStartNewThread(from: "a"))
        #expect(!mirror.shouldStartNewThread(from: "a-busy"))
        #expect(mirror.isThreadBusy("a-empty") == false)
        #expect(!mirror.shouldStartNewThread(from: "a-empty"))
        mirror.apply(.tasks([
            task("t0", bot: "a", thread: "a-busy", status: .running, at: 0),
            task("t1", bot: "a", thread: "a-empty", status: .running, at: 1)
        ]))
        #expect(mirror.shouldStartNewThread(from: "a-busy"))
        #expect(mirror.shouldStartNewThread(from: "a-empty"))
        #expect(mirror.isThreadBusy("a-empty"))
    }

    @Test("系统后台话题（schedule 与非项目 dispatch）不进私聊列表、切换、未读与忙闲；项目内 dispatch 保留可见")
    func systemBackgroundThreadsFiltered() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let user = makeThread("a-user", bot: "a")
        let schedule = BotThread(id: "a-sched", botId: "a", title: "sched", kind: .schedule)
        let privateDispatch = BotThread(id: "a-dispatch", botId: "a", title: "dispatch", kind: .dispatch)
        let projectDispatch = BotThread(id: "a-proj-dispatch", botId: "a", projectId: "p1", title: "proj", kind: .dispatch)
        let project = Project(id: "p1", name: "P", leadBotId: "a")
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(
            upserted: [def, user, schedule, privateDispatch, projectDispatch],
            removedIds: []
        )))

        #expect(mirror.threads(for: "a").map(\.id) == ["a", "a-user"])
        #expect(mirror.switchItems(for: bot).map(\.id) == ["a", "a-user"])
        #expect(mirror.runnableThreads.map(\.id) == ["a", "a-user", "a-proj-dispatch"])
        #expect(mirror.projectThreads(projectId: "p1").map(\.id) == ["a-proj-dispatch"])
        #expect(mirror.isThreadWritable(projectDispatch))
        #expect(mirror.isSystemBackgroundConversation("a-sched"))
        #expect(mirror.isSystemBackgroundConversation("a-dispatch"))
        #expect(!mirror.isSystemBackgroundConversation("a-user"))
        #expect(!mirror.isSystemBackgroundConversation("a-proj-dispatch"))
        #expect(mirror.projectId(forConversation: "a-proj-dispatch") == "p1")
        #expect(mirror.projectId(forConversation: "a-user") == nil)

        mirror.apply(.readCursors([
            "a": Date(timeIntervalSince1970: 100),
            "a-user": Date(timeIntervalSince1970: 100),
            "a-sched": Date(timeIntervalSince1970: 100),
            "a-dispatch": Date(timeIntervalSince1970: 100),
            "a-proj-dispatch": Date(timeIntervalSince1970: 100),
        ]))
        var tasks: [DispatchTask] = []
        for (index, threadID) in ["a-user", "a-sched", "a-dispatch"].enumerated() {
            var item = task("t\(index)", bot: "a", thread: threadID, at: 101)
            item.reply = TaskReply(text: "回复", createdAt: Date(timeIntervalSince1970: 102))
            tasks.append(item)
        }
        mirror.apply(.tasks(tasks))
        #expect(mirror.totalUnreadCount == 1)
        #expect(mirror.unreadCount(forBot: bot) == 1)

        mirror.apply(.threadStatuses([
            "a": BotRuntimeStatus(state: .idle),
            "a-user": BotRuntimeStatus(state: .idle),
            "a-sched": BotRuntimeStatus(state: .working),
            "a-dispatch": BotRuntimeStatus(state: .working),
        ]))
        #expect(!mirror.isBotBusy(bot))
        #expect(mirror.status(of: bot).state == .idle)

        mirror.apply(.threadStatuses(["a-user": BotRuntimeStatus(state: .working)]))
        #expect(mirror.isBotBusy(bot))
        #expect(mirror.status(of: bot).state == .working)
    }

    @Test("连续两次快照少一个话题：threads 整表替换移除旧话题")
    func fullSnapshotReplacesThreads() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let other = makeThread("a-2", bot: "a")
        var t = task("t2", bot: "a", thread: "a-2", at: 101)
        t.reply = TaskReply(text: "回复", createdAt: Date(timeIntervalSince1970: 102))
        let cursors = ["a": Date(timeIntervalSince1970: 100), "a-2": Date(timeIntervalSince1970: 100)]
        let first = EngineSnapshot(
            bots: [bot], agents: [], threads: [def, other], tasks: [t],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            readCursors: cursors
        )
        for event in first.events { mirror.apply(event) }
        #expect(mirror.threads.map(\.id) == ["a", "a-2"])
        #expect(mirror.totalUnreadCount == 1)

        let second = EngineSnapshot(
            bots: [bot], agents: [], threads: [def], tasks: [t],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            readCursors: cursors
        )
        for event in second.events {
            mirror.apply(event)
        }
        #expect(mirror.threads.map(\.id) == ["a"])
        #expect(mirror.target(for: "a-2") == nil)
        #expect(mirror.totalUnreadCount == 0)
        #expect(mirror.unreadCount(forBot: bot) == 0)
    }

    @Test("移除话题后总未读归零；历史任务不补回已关闭话题")
    func removingThreadClearsUnread() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let other = makeThread("a-2", bot: "a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, other], removedIds: [])))
        mirror.apply(.readCursors(["a": Date(timeIntervalSince1970: 100), "a-2": Date(timeIntervalSince1970: 100)]))
        var t = task("t2", bot: "a", thread: "a-2", at: 101)
        t.reply = TaskReply(text: "回复", createdAt: Date(timeIntervalSince1970: 102))
        mirror.apply(.tasks([t]))
        #expect(mirror.totalUnreadCount == 1)

        mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["a-2"])))
        #expect(mirror.totalUnreadCount == 0)
        #expect(mirror.unreadCount(forBot: bot) == 0)
        #expect(mirror.unreadCount(for: "a-2") == 0)
        #expect(mirror.tasks(for: "a-2").map(\.id) == ["t2"])
    }

    @Test("缓存加载期未读回退只补现有 Bot 默认话题，不推导历史话题")
    func unreadFallbackOnlyCoversBotDefaults() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        mirror.apply(.bots([bot]))
        mirror.apply(.readCursors(["a": Date(timeIntervalSince1970: 100), "a-closed": Date(timeIntervalSince1970: 100)]))
        var defTask = task("t1", bot: "a", at: 101)
        defTask.reply = TaskReply(text: "默认话题回复", createdAt: Date(timeIntervalSince1970: 102))
        var closedTask = task("t2", bot: "a", thread: "a-closed", at: 101)
        closedTask.reply = TaskReply(text: "已关闭话题回复", createdAt: Date(timeIntervalSince1970: 102))
        mirror.apply(.tasks([defTask, closedTask]))

        #expect(mirror.unreadCount(for: "a") == 1)
        #expect(mirror.unreadCount(for: "a-closed") == 0)
        #expect(mirror.totalUnreadCount == 1)
        #expect(mirror.unreadCount(forBot: bot) == 1)
    }

    @Test("未读按话题分别统计；Bot 行展示汇总未读")
    func unreadPerThreadAndBotAggregate() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = makeThread("a", bot: "a", kind: .default)
        let other = makeThread("a-2", bot: "a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, other], removedIds: [])))
        let base = Date(timeIntervalSince1970: 100)
        mirror.apply(.readCursors(["a": base, "a-2": base]))
        var t1 = task("t1", bot: "a", thread: "a", at: 101)
        t1.reply = TaskReply(text: "回复 1", createdAt: base.addingTimeInterval(2))
        var t2 = task("t2", bot: "a", thread: "a-2", at: 102)
        t2.reply = TaskReply(text: "回复 2", createdAt: base.addingTimeInterval(3))
        mirror.apply(.tasks([t1, t2]))
        #expect(mirror.unreadCount(for: "a") == 1)
        #expect(mirror.unreadCount(for: "a-2") == 1)
        #expect(mirror.unreadCount(forBot: bot) == 2)
        mirror.markReadLocally(conversationId: "a", at: base.addingTimeInterval(10))
        #expect(mirror.unreadCount(for: "a") == 0)
        #expect(mirror.unreadCount(for: "a-2") == 1)
        #expect(mirror.unreadCount(forBot: bot) == 1)
    }
}

@MainActor
@Suite("分享推荐：每个话题里用户最近发的一条消息")
struct LatestUserMessageTests {
    private func task(_ id: String, bot: String = "a", thread: String? = nil, at seconds: TimeInterval, configure: (inout DispatchTask) -> Void = { _ in }) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, threadId: thread ?? bot, createdAt: Date(timeIntervalSince1970: seconds)
        )
        configure(&task)
        return task
    }

    @Test("只算用户本人发的：跳过 Bot 之间的消息、飞书消息与主动推送；按话题各取最新一条")
    func picksLatestUserAuthoredTask() {
        let mirror = EngineMirror()
        mirror.apply(.tasks([
            task("bot-msg", at: 5) { $0.senderBotId = "b" },
            task("proactive", at: 4) { $0.label = "定时任务 · 日报" },
            task("mine-new", at: 3),
            task("mine-old", at: 1),
            task("b-mine", bot: "b", at: 2),
            task("topic-mine", thread: "a-2", at: 2)
        ]))
        #expect(mirror.latestUserMessageIds == ["a": "mine-new", "b": "b-mine", "a-2": "topic-mine"])
    }
}

@Suite("顶栏定时任务角标汇总（Mac 与 iOS 共用）")
@MainActor
struct EngineMirrorScheduleBadgeTests {
    private func bot(_ id: String) -> Bot {
        Bot(id: id, name: "Bot-\(id)", agentId: "claude", workspacePath: "/tmp/\(id)")
    }

    private func schedule(
        _ id: String,
        botId: String,
        enabled: Bool = true,
        lastStatus: ScheduleRunStatus? = nil
    ) -> BotSchedule {
        BotSchedule(
            id: id,
            botId: botId,
            name: id,
            kind: .cron(expression: "0 9 * * *"),
            prompt: "hi",
            enabled: enabled,
            lastStatus: lastStatus
        )
    }

    @Test("仅统计当前 Bot 已启用的定时任务，并按失败任务 / blocked / error 汇总告警级别与文案")
    func summarizesSchedulesAndAlerts() {
        let a = bot("a")
        let b = bot("b")
        let mirror = EngineMirror()

        mirror.apply(.schedules([
            schedule("s1", botId: "a", enabled: true),
            schedule("s2", botId: "a", enabled: false),
            schedule("s3", botId: "b", enabled: true, lastStatus: .failed(message: "boom"))
        ]))
        #expect(mirror.enabledScheduleCount(for: a) == 1)
        #expect(mirror.scheduleAlertLevel(for: a) == nil)
        #expect(mirror.scheduleAlertSummary(for: a) == nil)

        #expect(mirror.enabledScheduleCount(for: b) == 1)
        #expect(mirror.scheduleAlertLevel(for: b) == .warning)
        #expect(mirror.scheduleAlertSummary(for: b) != nil)

        // 某个任务的话题 blocked 为 warning
        mirror.apply(.threadStatuses([
            "s1": BotRuntimeStatus(state: .blocked, message: "waiting")
        ]))
        #expect(mirror.scheduleAlertLevel(for: a) == .warning)
        #expect(mirror.scheduleAlertSummary(for: a) != nil)

        // 后台定时话题上报错误为 error（优先级最高）
        mirror.apply(.threadStatuses([
            "s1": BotRuntimeStatus(state: .idle, errorMessage: "rate limit")
        ]))
        #expect(mirror.scheduleAlertLevel(for: a) == .error)
        #expect(mirror.scheduleAlertSummary(for: a) != nil)
        #expect(mirror.scheduleAlertLevel(for: b) == .warning)
    }

    @Test("独立任务按自己的话题展示运行态，主会话任务按 activeScheduleId 归属")
    func resolvesActiveRuntimeStatusPerScheduleRow() throws {
        let a = bot("a")
        let mirror = EngineMirror()
        let iso1 = BotSchedule(
            id: "s-iso-1", botId: a.id, name: "飞书轮询",
            kind: .cron(expression: "* * * * *"), prompt: "poll",
            sessionMode: .isolated, enabled: true
        )
        let iso2 = BotSchedule(
            id: "s-iso-2", botId: a.id, name: "告警巡检",
            kind: .cron(expression: "*/30 * * * *"), prompt: "alert",
            sessionMode: .isolated, enabled: true
        )
        let mainSched = BotSchedule(
            id: "s-main-1", botId: a.id, name: "开会提醒",
            kind: .once(fireAt: Date().addingTimeInterval(60)), prompt: "meet",
            sessionMode: .main, enabled: true
        )
        mirror.apply(.schedules([iso1, iso2, mainSched]))

        // 1. 独立任务各看自己的话题：只命中该任务行
        mirror.apply(.threadStatuses([
            iso1.id: BotRuntimeStatus(state: .working, message: "轮询中", activeScheduleId: iso1.id)
        ]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso2, of: a) == nil)
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a) == nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso1) != nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso2) == nil)

        // 2. 两个任务的会话可同时执行
        mirror.apply(.threadStatuses([
            iso1.id: BotRuntimeStatus(state: .working),
            iso2.id: BotRuntimeStatus(state: .blocked)
        ]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso2, of: a)?.state == .blocked)

        // 3. 会话回到空闲无错时不再显示执行中，但仍算在线（可打开终端）
        mirror.apply(.threadStatuses([iso1.id: BotRuntimeStatus(state: .idle)]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a) == nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso1) != nil)

        // 5. 主会话带 activeScheduleId 时准确归属到主会话定时任务
        mirror.apply(.threadStatuses([a.id: BotRuntimeStatus(state: .working, activeScheduleId: nil)]))
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a) == nil)
        mirror.apply(.threadStatuses([a.id: BotRuntimeStatus(state: .working, activeScheduleId: mainSched.id)]))
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a) == nil)

        // 6. BotRuntimeStatus 兼容旧版 JSON
        let legacyData = Data(#"{"state":"working","message":"old"}"#.utf8)
        let decoded = try JSONDecoder().decode(BotRuntimeStatus.self, from: legacyData)
        #expect(decoded.state == .working)
        #expect(decoded.activeScheduleId == nil)
    }
}

@MainActor
@Suite("话题切换入口仅服务私聊")
struct ThreadSwitcherAvailabilityTests {
    private func makeMirror() -> (EngineMirror, Bot) {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let def = BotThread(id: "a", botId: "a", title: "a", kind: .default)
        let user = BotThread(id: "a-user", botId: "a", title: "a-user")
        let project = BotThread(id: "a-project", botId: "a", projectId: "p1", title: "项目话题")
        let schedule = BotThread(id: "a-schedule", botId: "a", title: "定时", kind: .schedule)
        let privateDispatch = BotThread(id: "a-dispatch", botId: "a", title: "派单", kind: .dispatch)
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [def, user, project, schedule, privateDispatch], removedIds: [])))
        return (mirror, bot)
    }

    @Test("T5.1 话题切换入口只对私聊开放：项目话题、系统后台话题与未知 ID 均不允许")
    func allowsThreadSwitchingOnlyForPrivateThreads() {
        let (mirror, _) = makeMirror()

        #expect(mirror.allowsThreadSwitching(threadId: "a"))
        #expect(mirror.allowsThreadSwitching(threadId: "a-user"))
        #expect(!mirror.allowsThreadSwitching(threadId: "a-project"))
        #expect(!mirror.allowsThreadSwitching(threadId: "a-schedule"))
        #expect(!mirror.allowsThreadSwitching(threadId: "a-dispatch"))
        #expect(!mirror.allowsThreadSwitching(threadId: "missing"))
    }

    @Test("T5.2 iOS 顶栏长按与话题列表可用性：项目话题关闭、私聊开启")
    func iosTitleLongPressAvailabilityMatchesProjectScope() {
        let (mirror, bot) = makeMirror()

        let privatePresentation = ThreadSwitcherPresentation(mirror: mirror, bot: bot, threadId: "a-user")
        let projectPresentation = ThreadSwitcherPresentation(mirror: mirror, bot: bot, threadId: "a-project")
        #expect(privatePresentation.allowsThreadSwitching)
        #expect(!privatePresentation.items.isEmpty)
        #expect(!projectPresentation.allowsThreadSwitching)
        #expect(projectPresentation.items.isEmpty)
    }

    @Test("T5.3 Mac 顶栏话题按钮视图模型：项目话题不渲染，私聊渲染")
    func macThreadButtonPresentationMatchesProjectScope() {
        let (mirror, bot) = makeMirror()

        #expect(ThreadSwitcherPresentation(mirror: mirror, bot: bot, threadId: "a-user").allowsThreadSwitching)
        #expect(!ThreadSwitcherPresentation(mirror: mirror, bot: bot, threadId: "a-project").allowsThreadSwitching)
    }

    @Test("⌘N 新建会话入口复用话题切换判定：项目话题与系统后台话题拒绝，私聊与项目主页放行")
    func newThreadShortcutDecisionReusesThreadSwitching() {
        let (mirror, _) = makeMirror()

        #expect(mirror.newThreadShortcutDecision(threadId: "a-project", isOnProjectHome: true) == .startProjectDraft)
        #expect(mirror.newThreadShortcutDecision(threadId: nil, isOnProjectHome: true) == .startProjectDraft)
        #expect(mirror.newThreadShortcutDecision(threadId: "a", isOnProjectHome: false) == .startPrivateThread)
        #expect(mirror.newThreadShortcutDecision(threadId: "a-user", isOnProjectHome: false) == .startPrivateThread)
        #expect(mirror.newThreadShortcutDecision(threadId: "a-project", isOnProjectHome: false) == .denied)
        #expect(mirror.newThreadShortcutDecision(threadId: "a-schedule", isOnProjectHome: false) == .denied)
        #expect(mirror.newThreadShortcutDecision(threadId: "a-dispatch", isOnProjectHome: false) == .denied)
        #expect(mirror.newThreadShortcutDecision(threadId: "missing", isOnProjectHome: false) == .denied)
        #expect(mirror.newThreadShortcutDecision(threadId: nil, isOnProjectHome: false) == .denied)
    }
}
