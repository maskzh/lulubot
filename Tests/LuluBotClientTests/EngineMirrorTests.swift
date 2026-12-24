import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("引擎状态镜像")
struct EngineMirrorTests {
    private func task(_ id: String, bot: String, group: String? = nil, status: DispatchTaskStatus = .completed, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, groupId: group, createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        return task
    }

    @Test("Bot 详情可切换的 Agent：按 server 探测到已安装的列出，并始终保留当前在用的；还没拿到探测结果时列出全部")
    func switchableAgentsKeepCurrent() {
        let mirror = EngineMirror()
        let bot = Bot(name: "W", agentId: "pi", workspacePath: "/tmp/w")
        mirror.apply(.agents([.claudeCode, .codex, .pi]))
        // server 还没报已安装集合：全部列出，选择器不会因本机探测未完成而变成只剩一项
        #expect(mirror.switchableAgents(for: bot).map(\.id) == ["claude-code", "codex", "pi"])
        // 探测结果里没有当前 Agent（未安装 / 探测超时）时仍保留选中项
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

    @Test("任务按会话索引：单聊按 Bot、群聊按群，组内旧的在前")
    func indexesTasksByConversation() {
        let mirror = EngineMirror()
        // server 推来的任务新的在前
        mirror.apply(.tasks([
            task("t3", bot: "a", at: 3),
            task("g1", bot: "a", group: "g", at: 2),
            task("t1", bot: "a", at: 1)
        ]))
        #expect(mirror.tasks(for: "a").map(\.id) == ["t1", "t3"])
        #expect(mirror.tasks(for: "g").map(\.id) == ["g1"])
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

    @Test("群成员按群里顺序且跳过已删除的 Bot；正在回应的成员按开始先后排列")
    func groupMembersAndBusyMembers() {
        let mirror = EngineMirror()
        let a = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let b = Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        let group = BotGroup(id: "g", name: "群", memberIds: ["b", "gone", "a"])
        mirror.apply(.bots([a, b]))
        mirror.apply(.tasks([
            task("g3", bot: "a", group: "g", status: .running, at: 3),
            task("g2", bot: "b", group: "g", status: .running, at: 2),
            task("g1", bot: "a", group: "g", at: 1)
        ]))
        #expect(mirror.members(of: group).map(\.id) == ["b", "a"])
        #expect(mirror.busyMembers(of: group).map(\.bot.id) == ["b", "a"])
    }

    @Test("按会话取成员：单聊是 Bot 自己，群聊是群成员")
    func membersOfTarget() {
        let mirror = EngineMirror()
        let a = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let b = Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        mirror.apply(.bots([a, b]))
        #expect(mirror.members(of: ChatTarget.bot(a)).map(\.id) == ["a"])
        #expect(mirror.members(of: ChatTarget.group(BotGroup(id: "g", name: "群", memberIds: ["b", "a"]))).map(\.id) == ["b", "a"])
    }

    @Test("置顶切换：先乐观更新本地镜像，返回 setConversationPinned；状态未变不发请求")
    func togglePinUpdatesMirrorAndReturnsRequest() throws {
        let mirror = EngineMirror()
        mirror.apply(.bots(["a", "b"].map { Bot(id: $0, name: $0, agentId: "codex", workspacePath: "/tmp/\($0)") }))
        #expect(mirror.railIds == ["a", "b"])
        let request = try #require(mirror.togglePin("b"))
        #expect(mirror.isPinned("b"))
        guard case .setConversationPinned(let id, let pinned) = request else {
            Issue.record("预期返回 setConversationPinned 请求")
            return
        }
        #expect(id == "b")
        #expect(pinned == true)
        #expect(mirror.setPinned("b", pinned: true) == nil)
        let unpin = try #require(mirror.setPinned("b", pinned: false))
        guard case .setConversationPinned(let id2, let pinned2) = unpin else {
            Issue.record("预期返回 setConversationPinned 请求")
            return
        }
        #expect(id2 == "b")
        #expect(pinned2 == false)
        #expect(!mirror.isPinned("b"))
        #expect(mirror.togglePin("missing") == nil)
    }

    @Test("有进行中任务时 Bot 立即显示为工作中")
    func pendingTaskShowsWorking() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        mirror.apply(.bots([bot]))
        mirror.apply(.botStatuses(["a": BotRuntimeStatus(state: .idle)]))
        #expect(mirror.status(of: bot).state == .idle)
        mirror.apply(.tasks([task("t1", bot: "a", status: .running, at: 1)]))
        #expect(mirror.status(of: bot).state == .working)
    }

    @Test("关闭协作能力的 Bot 在可建群列表中被隔离，在 @ 菜单中保留为禁用态")
    func collaborationDisabledBotsAreDisabledInMentionCatalog() {
        let mirror = EngineMirror()
        let alice = Bot(id: "a", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        let bob = Bot(id: "b", name: "Bob", agentId: "codex", workspacePath: "/tmp/b")
        let solo = Bot(id: "s", name: "Solo", agentId: "codex", workspacePath: "/tmp/s")
            .togglingToolGroup(.collaboration, enabled: false)
        let group = BotGroup(id: "g", name: "产品组", memberIds: [alice.id, bob.id])

        mirror.apply(.bots([alice, bob, solo]))
        mirror.apply(.groups([group]))
        mirror.apply(.sharedSkills(["code-review"]))

        // 可协作列表仍过滤关闭协作的 Bot（建群硬隔离不变）
        #expect(mirror.collaborativeBots.map(\.id) == [alice.id, bob.id])

        // 单聊开启协作的 Bot：其他开启协作的 Bot 可用，目标关闭协作的 Solo 保留为禁用态
        let aliceCatalog = mirror.mentionCatalog(for: .bot(alice))
        let aliceBotItems = aliceCatalog.filter { $0.category == .bot }
        #expect(aliceBotItems.map(\.referenceName) == ["Bob", "Solo"])
        let bobFromAlice = aliceBotItems.first { $0.referenceName == "Bob" }
        let soloFromAlice = aliceBotItems.first { $0.referenceName == "Solo" }
        #expect(bobFromAlice?.isDisabled == false)
        #expect(bobFromAlice?.disabledReason == nil)
        #expect(soloFromAlice?.isDisabled == true)
        #expect(soloFromAlice?.disabledReason == L("未开启协作", "Collaboration disabled"))
        #expect(aliceCatalog.contains { $0.category == .skill && $0.referenceName == "code-review" })

        // 单聊关闭协作的 Bot：其余 Bot 均保留为禁用态，提示当前 Bot 未开启协作；自身技能保留可用
        let soloCatalog = mirror.mentionCatalog(for: .bot(solo), botSkills: ["solo-skill"])
        let soloBotItems = soloCatalog.filter { $0.category == .bot }
        #expect(soloBotItems.map(\.referenceName) == ["Alice", "Bob"])
        #expect(soloBotItems.allSatisfy { $0.isDisabled && $0.disabledReason == L("当前 Bot 未开启协作", "Collaboration disabled for current Bot") })
        #expect(soloCatalog.contains { $0.category == .skill && $0.referenceName == "solo-skill" && !$0.isDisabled })

        // 群聊：保留所有 Bot，关闭协作的 Solo 为禁用态
        let groupCatalog = mirror.mentionCatalog(for: .group(group))
        let groupBotItems = groupCatalog.filter { $0.category == .bot }
        #expect(groupBotItems.map(\.referenceName) == ["Alice", "Bob", "Solo"])
        #expect(groupBotItems.first { $0.referenceName == "Alice" }?.isDisabled == false)
        #expect(groupBotItems.first { $0.referenceName == "Bob" }?.isDisabled == false)
        let soloFromGroup = groupBotItems.first { $0.referenceName == "Solo" }
        #expect(soloFromGroup?.isDisabled == true)
        #expect(soloFromGroup?.disabledReason == L("未开启协作", "Collaboration disabled"))
    }

    @Test("mentionCatalog 缓存命中并在技能、开关或 Bot 变化时自动失效")
    func mentionCatalogCacheInvalidation() {
        let mirror = EngineMirror()
        let alice = Bot(id: "alice", name: "Alice", agentId: "codex", workspacePath: "/tmp/a")
        mirror.apply(.bots([alice]))
        mirror.apply(.sharedSkills(["skill-a", "skill-b"]))

        let first = mirror.mentionCatalog(for: .bot(alice))
        let second = mirror.mentionCatalog(for: .bot(alice))
        #expect(first == second)
        #expect(first.filter { $0.category == .skill }.map(\.referenceName) == ["skill-a", "skill-b"])

        // 共享技能变更后缓存失效
        mirror.apply(.sharedSkills(["skill-a", "skill-b", "skill-c"]))
        let afterSkillUpdate = mirror.mentionCatalog(for: .bot(alice))
        #expect(afterSkillUpdate.filter { $0.category == .skill }.map(\.referenceName) == ["skill-a", "skill-b", "skill-c"])

        // 传入专属 botSkills 时区分缓存键
        let customSkills = mirror.mentionCatalog(for: .bot(alice), botSkills: ["custom-1"])
        #expect(customSkills.filter { $0.category == .skill }.map(\.referenceName) == ["custom-1"])

        // 本地偏好变更后缓存失效
        var preferences = ClientPreferences()
        preferences.enableCalendar = false
        let afterPreferences = mirror.mentionCatalog(for: .bot(alice), preferences: preferences)
        #expect(!afterPreferences.contains { $0.referenceName == "calendar" })

        // 服务端设置替换事件更新镜像
        var serverSettings = ServerSettings()
        serverSettings.enableRemoteAccess = true
        #expect(mirror.apply(.serverSettings(serverSettings)))
        #expect(mirror.serverSettings == serverSettings)
        #expect(!mirror.apply(.serverSettings(serverSettings)))
    }

    @Test("空话题且离线时禁止开启新话题；有对话或会话在线时允许")
    func canStartNewTopicTracksConversationAndStatus() {
        let mirror = EngineMirror()
        let fresh = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a", hasConversation: false)
        mirror.apply(.bots([fresh]))
        #expect(!mirror.canStartNewTopic(fresh))

        // 会话在线时允许开启新话题
        mirror.apply(.botStatuses(["a": BotRuntimeStatus(state: .idle)]))
        #expect(mirror.canStartNewTopic(fresh))

        // 回到离线但已有对话记录时仍允许开启新话题
        mirror.apply(.botStatuses(["a": BotRuntimeStatus(state: .offline)]))
        var talked = fresh
        talked.hasConversation = true
        mirror.apply(.bots([talked]))
        #expect(mirror.canStartNewTopic(talked))

        // 存在子代理时禁止开启新话题；子代理结束后恢复
        let running = SubagentTerminalInfo(
            name: "sub-1",
            agentId: "claude-code",
            cwd: "/tmp/a",
            isLive: true,
            status: BotRuntimeStatus(state: .working)
        )
        mirror.apply(.subagents(["a": [running]]))
        #expect(mirror.hasSubagents(talked))
        #expect(!mirror.canStartNewTopic(talked))
        mirror.apply(.subagents([:]))
        #expect(!mirror.hasSubagents(talked))
        #expect(mirror.canStartNewTopic(talked))
    }
}

@MainActor
@Suite("分享推荐：每个会话里用户最近发的一条消息")
struct LatestUserMessageTests {
    private func task(_ id: String, bot: String = "a", at seconds: TimeInterval, configure: (inout DispatchTask) -> Void = { _ in }) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, groupId: nil, createdAt: Date(timeIntervalSince1970: seconds)
        )
        configure(&task)
        return task
    }

    @Test("只算用户本人发的：跳过 Bot 之间的消息、飞书消息与主动推送；取每个会话最新的一条")
    func picksLatestUserAuthoredTask() {
        let mirror = EngineMirror()
        mirror.apply(.tasks([
            task("bot-msg", at: 5) { $0.senderBotId = "b" },
            task("proactive", at: 4) { $0.label = "定时任务 · 日报" },
            task("mine-new", at: 3),
            task("mine-old", at: 1),
            task("b-mine", bot: "b", at: 2)
        ]))
        #expect(mirror.latestUserMessageIds == ["a": "mine-new", "b": "b-mine"])
    }
}

@Suite("顶栏定时任务角标汇总（Mac 与 iOS 共用）")
@MainActor
struct EngineMirrorScheduleBadgeTests {
    private func bot(_ id: String) -> Bot {
        Bot(id: id, name: "Bot-\(id)", agentId: "claude", workspacePath: "/tmp/\(id)", herdrSessionName: "bot-\(id)")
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

        // 存在失败定时任务时为 warning
        #expect(mirror.enabledScheduleCount(for: b) == 1)
        #expect(mirror.scheduleAlertLevel(for: b) == .warning)
        #expect(mirror.scheduleAlertSummary(for: b) != nil)

        // 某个任务的后台会话 blocked 为 warning（按任务 id 归属到所属 Bot）
        mirror.apply(.scheduleSessionStatuses([
            "s1": BotRuntimeStatus(state: .blocked, message: "waiting")
        ]))
        #expect(mirror.scheduleAlertLevel(for: a) == .warning)
        #expect(mirror.scheduleAlertSummary(for: a) != nil)

        // 后台定时会话上报错误为 error（优先级最高）
        mirror.apply(.scheduleSessionStatuses([
            "s1": BotRuntimeStatus(state: .idle, errorMessage: "rate limit")
        ]))
        #expect(mirror.scheduleAlertLevel(for: a) == .error)
        #expect(mirror.scheduleAlertSummary(for: a) != nil)
        #expect(mirror.scheduleAlertLevel(for: b) == .warning)
    }

    @Test("独立任务按自己的会话展示运行态，主会话任务按 activeScheduleId 归属")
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

        // 1. 独立任务各看自己的会话：只命中该任务行
        mirror.apply(.scheduleSessionStatuses([
            iso1.id: BotRuntimeStatus(state: .working, message: "轮询中", activeScheduleId: iso1.id)
        ]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso2, of: a) == nil)
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a) == nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso1) != nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso2) == nil)

        // 2. 两个任务的会话可同时执行
        mirror.apply(.scheduleSessionStatuses([
            iso1.id: BotRuntimeStatus(state: .working),
            iso2.id: BotRuntimeStatus(state: .blocked)
        ]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso2, of: a)?.state == .blocked)

        // 3. 会话回到空闲无错时不再显示执行中，但仍算在线（可打开终端）
        mirror.apply(.scheduleSessionStatuses([iso1.id: BotRuntimeStatus(state: .idle)]))
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a) == nil)
        #expect(mirror.onlineScheduleSessionStatus(for: iso1) != nil)

        // 5. 主会话带 activeScheduleId 时准确归属到主会话定时任务；普通对话（activeScheduleId == nil）不误标
        mirror.apply(.botStatuses([a.id: BotRuntimeStatus(state: .working, activeScheduleId: nil)]))
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a) == nil)
        mirror.apply(.botStatuses([a.id: BotRuntimeStatus(state: .working, activeScheduleId: mainSched.id)]))
        #expect(mirror.activeRuntimeStatus(for: mainSched, of: a)?.state == .working)
        #expect(mirror.activeRuntimeStatus(for: iso1, of: a) == nil)

        // 6. BotRuntimeStatus 兼容旧版 JSON（缺少 activeScheduleId 字段时解码为 nil）
        let legacyData = Data(#"{"state":"working","message":"old"}"#.utf8)
        let decoded = try JSONDecoder().decode(BotRuntimeStatus.self, from: legacyData)
        #expect(decoded.state == .working)
        #expect(decoded.activeScheduleId == nil)
    }
}
