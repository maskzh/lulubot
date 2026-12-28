import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotDesign
@testable import LuluBotKit

@MainActor
@Suite("P2 项目协议、镜像派生与共享状态")
struct ProjectClientTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String, name: String? = nil, projectId: String? = nil, isLead: Bool = false) -> Bot {
        Bot(
            id: id,
            name: name ?? id,
            agentId: "codex",
            workspacePath: "/tmp/\(id)",
            createdAt: baseDate,
            isLead: isLead,
            projectId: projectId
        )
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String? = nil,
        kind: ThreadKind = .user,
        lastActiveAt seconds: TimeInterval = 0
    ) -> BotThread {
        BotThread(
            id: id,
            botId: botId,
            projectId: projectId,
            title: id,
            kind: kind,
            lastActiveAt: baseDate.addingTimeInterval(seconds)
        )
    }

    private func makeProject(
        _ id: String = "prj-1",
        name: String = "项目一",
        dir: String? = nil,
        leadBotId: String = "lead",
        memberBotIds: [String] = [],
        status: ProjectStatus = .active,
        archivedAt: Date? = nil
    ) -> Project {
        Project(
            id: id,
            name: name,
            dir: dir,
            leadBotId: leadBotId,
            memberBotIds: memberBotIds,
            status: status,
            createdAt: baseDate,
            archivedAt: archivedAt
        )
    }

    private func task(_ id: String, bot: String, thread: String, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot,
            botName: bot,
            prompt: id,
            threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.status = .completed
        task.reply = TaskReply(text: "reply", createdAt: baseDate.addingTimeInterval(seconds + 1))
        return task
    }

    @Test("Bot / Thread 解码 projectId，Project 模型严格对齐 Go JSON 字段")
    func decodesProtocolProjectModels() throws {
        let botThreadJSON = Data(#"""
        {"id":"t-1","botId":"b-1","projectId":"prj-1","title":"话题","kind":"user","status":"open",
         "runDir":"/tmp/t-1","launchMode":"hosted","agentId":"codex","generation":0,
         "session":{"integration":"codex","externalId":"","state":"none"},
         "createdAt":"2026-12-26T09:30:00Z","updatedAt":"2026-12-26T09:30:00Z","lastActiveAt":"2026-12-26T09:30:00Z"}
        """#.utf8)
        let thread = try EngineProtocol.decode(BotThread.self, from: botThreadJSON)
        #expect(thread.projectId == "prj-1")

        let botJSON = Data(#"""
        {"id":"b-1","name":"项目角色","agentId":"codex","workspacePath":"/tmp/b-1","memoryNamespace":"bot-b-1",
         "enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-26T09:30:00Z","isLead":false,
         "imChannels":[],"disabledToolGroups":[],"projectId":"prj-1"}
        """#.utf8)
        let bot = try EngineProtocol.decode(Bot.self, from: botJSON)
        #expect(bot.projectId == "prj-1")

        let projectJSON = Data(#"""
        {"id":"prj-1","name":"项目一","dir":"/tmp/work","leadBotId":"lead","memberBotIds":["m-1"],
         "status":"archived","createdAt":"2026-12-26T09:30:00Z","archivedAt":"2026-12-26T10:00:00Z"}
        """#.utf8)
        let project = try EngineProtocol.decode(Project.self, from: projectJSON)
        #expect(project.id == "prj-1")
        #expect(project.dir == "/tmp/work")
        #expect(project.leadBotId == "lead")
        #expect(project.memberBotIds == ["m-1"])
        #expect(project.status == .archived)
        #expect(project.archivedAt != nil)

        let resultJSON = Data(#"""
        {"project":{"id":"prj-1","name":"项目一","leadBotId":"lead","memberBotIds":[],"status":"active",
          "createdAt":"2026-12-26T09:30:00Z"},"blockers":["话题运行中"],"needsConfirm":true,"archived":false}
        """#.utf8)
        let result = try EngineProtocol.decode(ProjectResult.self, from: resultJSON)
        #expect(result.project.id == "prj-1")
        #expect(result.blockers == ["话题运行中"])
        #expect(result.needsConfirm == true)
        #expect(result.archived == false)
    }

    @Test("项目 RPC 请求与应答、projects 事件与快照字段编解码字节级对齐")
    func encodesProjectRequestsEventsAndSnapshot() throws {
        let cases: [(EngineRequest, String, [String: AnyHashable])] = [
            (.createProject(name: "新项目", dir: "/tmp/p", leadBotId: "bot-1"), "createProject", ["name": "新项目", "dir": "/tmp/p", "leadBotId": "bot-1"]),
            (.updateProject(projectId: "prj-1", name: "改名", clearDir: true, leadBotId: "bot-2"), "updateProject", ["projectId": "prj-1", "name": "改名", "clearDir": true, "leadBotId": "bot-2"]),
            (.inviteProjectMember(projectId: "prj-1", botId: "bot-2"), "inviteProjectMember", ["projectId": "prj-1", "botId": "bot-2"]),
            (.removeProjectMember(projectId: "prj-1", botId: "bot-2"), "removeProjectMember", ["projectId": "prj-1", "botId": "bot-2"]),
            (.archiveProject(projectId: "prj-1", confirm: true), "archiveProject", ["projectId": "prj-1", "confirm": true]),
            (.createThread(botId: "bot-1", title: "话题", projectId: "prj-1"), "createThread", ["botId": "bot-1", "title": "话题", "projectId": "prj-1"])
        ]
        for (request, method, expected) in cases {
            let data = try EngineProtocol.encode(request)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["method"] as? String == method)
            let params = try #require(object["params"] as? [String: Any])
            for (key, value) in expected {
                if let stringValue = value as? String {
                    #expect(params[key] as? String == stringValue)
                } else if let boolValue = value as? Bool {
                    #expect(params[key] as? Bool == boolValue)
                } else {
                    Issue.record("未覆盖的参数类型：\(key)")
                }
            }
            let decoded = try EngineProtocol.decode(EngineRequest.self, from: data)
            #expect(decoded.encodedMethod == method)
        }

        // 归档预检应答：特征键 project
        let replyFrame = Data(#"{"id":7,"result":{"project":{"id":"prj-1","name":"P","leadBotId":"l","memberBotIds":[],"status":"active","createdAt":"2026-12-26T09:30:00Z"},"blockers":["b1"],"needsConfirm":true,"archived":false}}"#.utf8)
        let inbound = try EngineProtocol.decodeServerFrame(from: replyFrame)
        guard case .frame(.reply(let id, .project(let precheck))) = inbound else {
            Issue.record("应解码出 project 分支应答")
            return
        }
        #expect(id == 7)
        #expect(precheck.blockers == ["b1"])
        #expect(precheck.needsConfirm)

        // projects 在线事件
        let eventJSON = Data(#"""
        {"event":"projects","data":{
          "projects":[{"id":"prj-1","name":"P","leadBotId":"l","memberBotIds":["m"],"status":"active","createdAt":"2026-12-26T09:30:00Z"}]
        }}
        """#.utf8)
        let event = try EngineProtocol.decode(EngineEvent.self, from: eventJSON)
        guard case .projects(let projects) = event else {
            Issue.record("应解码为 .projects 事件")
            return
        }
        #expect(projects.map(\.id) == ["prj-1"])

        // 快照含 projects，且不输出已移除的卡片摘要字段
        let snapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [], surfaces: [], schedules: [],
            threadStatuses: [:], sessionTitles: [:], threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            projects: [makeProject()]
        )
        let encoded = try EngineProtocol.encode(snapshot)
        let snapshotObject = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((snapshotObject["projects"] as? [[String: Any]])?.first?["id"] as? String == "prj-1")
        let decodedSnapshot = try EngineProtocol.decode(EngineSnapshot.self, from: encoded)
        #expect(decodedSnapshot.projects.map(\.id) == ["prj-1"])
    }

    @Test("projects 事件与快照统一整表替换项目，覆盖 2 → 1 → 0")
    func replacesProjectsTable() {
        let mirror = EngineMirror()
        let p1 = makeProject("prj-1", name: "一", leadBotId: "lead")
        let p2 = makeProject("prj-2", name: "二", leadBotId: "lead", status: .archived, archivedAt: baseDate)

        #expect(mirror.apply(.projects([p1, p2])))
        #expect(mirror.projects.map(\.id) == ["prj-1", "prj-2"])
        #expect(mirror.activeProjects.map(\.id) == ["prj-1"])
        #expect(mirror.archivedProjects.map(\.id) == ["prj-2"])

        // 在线事件只带 prj-1：整表替换后旧的 prj-2 不残留
        var renamed = p1
        renamed.name = "一·改名"
        #expect(mirror.apply(.projects([renamed])))
        #expect(mirror.projects.map(\.id) == ["prj-1"])
        #expect(mirror.project(id: "prj-1")?.name == "一·改名")

        // 空事件清空全部项目
        #expect(mirror.apply(.projects([])))
        #expect(mirror.projects.isEmpty)
    }

    @Test("长期 Bot 列表严格过滤项目角色，项目成员按 Lead / 项目角色 / 受邀长期角色反查")
    func filtersLongTermBotsAndResolvesMembers() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lead", isLead: true)
        let invited = makeBot("invited", name: "受邀")
        let outsider = makeBot("outsider", name: "局外")
        let role = makeBot("role", name: "项目角色", projectId: "prj-1")
        mirror.apply(.bots([lead, invited, outsider, role]))
        mirror.apply(.projects([makeProject(leadBotId: "lead", memberBotIds: ["invited"])]))

        #expect(mirror.longTermBots.map(\.id) == ["lead", "invited", "outsider"])
        #expect(mirror.railIds == ["lead", "invited", "outsider"])

        let project = mirror.project(id: "prj-1")!
        let members = mirror.members(of: "prj-1")
        #expect(members.map(\.bot.id) == ["lead", "role", "invited"])
        #expect(members.map(\.role) == [.lead, .projectRole, .invited])
        #expect(mirror.inviteCandidates(for: "prj-1").map(\.id) == ["outsider"])

        // Lead 本身是项目角色时仍以 Lead 身份排在首位
        let roleLeadProject = makeProject("prj-2", leadBotId: "role2", memberBotIds: [])
        let role2 = makeBot("role2", projectId: "prj-2")
        mirror.apply(.bots([lead, invited, outsider, role, role2]))
        mirror.apply(.projects([roleLeadProject]))
        let second = mirror.project(id: "prj-2")!
        #expect(mirror.members(of: "prj-2").map(\.role) == [.lead])
    }

    @Test("项目内成员话题分组与成员反查")
    func groupsMemberThreads() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        let invited = makeBot("invited")
        mirror.apply(.bots([lead, role, invited]))
        let project = makeProject("prj-1", leadBotId: "lead", memberBotIds: ["invited"])
        mirror.apply(.projects([project]))

        let leadProjectThread = makeThread("t-lead", botId: "lead", projectId: "prj-1", lastActiveAt: 10)
        let leadDefault = makeThread("lead", botId: "lead", kind: .default, lastActiveAt: 99)
        let roleDefault = makeThread("role", botId: "role", projectId: "prj-1", kind: .default, lastActiveAt: 5)
        let roleSecond = makeThread("t-role", botId: "role", projectId: "prj-1", lastActiveAt: 20)
        let invitedThread = makeThread("t-inv", botId: "invited", projectId: "prj-1", lastActiveAt: 1)
        let otherProjectThread = makeThread("t-other", botId: "lead", projectId: "prj-2")
        let closed = BotThread(id: "t-closed", botId: "role", projectId: "prj-1", title: "closed", status: .closed)
        mirror.apply(.threads(ThreadDelta(
            upserted: [leadProjectThread, leadDefault, roleSecond, roleDefault, invitedThread, otherProjectThread, closed],
            removedIds: []
        )))

        #expect(mirror.projectThreads(projectId: "prj-1").map(\.id) == ["role", "t-role", "t-lead", "t-inv"])
        #expect(mirror.projectThreads(projectId: "prj-1", botId: "role").first?.id == "role")
        let members = mirror.members(of: "prj-1")
        #expect(members.map(\.bot.id) == ["lead", "role", "invited"])
        #expect(members[0].threads.map(\.thread.id) == ["t-lead"])
        #expect(members[1].threads.map(\.thread.id) == ["role", "t-role"])
        #expect(members[2].threads.map(\.thread.id) == ["t-inv"])
    }

    @Test("项目汇总忙闲/未读；归档与关闭话题后总未读不残留")
    func summarizesBusyUnreadAndClearsArchivedThreads() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        let project = makeProject("prj-1", leadBotId: "lead")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([project]))
        let leadThread = makeThread("t-lead", botId: "lead", projectId: "prj-1")
        let roleDefault = makeThread("role", botId: "role", projectId: "prj-1", kind: .default)
        let closedThread = BotThread(id: "t-closed", botId: "role", projectId: "prj-1", title: "closed", status: .closed)
        mirror.apply(.threads(ThreadDelta(upserted: [leadThread, roleDefault, closedThread], removedIds: [])))
        mirror.apply(.readCursors([
            "t-lead": baseDate,
            "role": baseDate,
            "t-closed": baseDate
        ]))
        mirror.apply(.tasks([
            task("a1", bot: "lead", thread: "t-lead", at: 1),
            task("a2", bot: "role", thread: "role", at: 2),
            task("a3", bot: "role", thread: "t-closed", at: 3)
        ]))
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 2)
        #expect(mirror.totalUnreadCount == 2)

        mirror.apply(.threadStatuses(["t-lead": BotRuntimeStatus(state: .blocked)]))
        #expect(mirror.isProjectBusy(projectId: "prj-1"))
        #expect(mirror.projectOverview(projectId: "prj-1")?.leadName == "lead")
        #expect(mirror.projectOverview(projectId: "prj-1")?.memberCount == 2)

        // 归档中：保留在项目区、判为只读且不计未读与忙闲
        var archiving = project
        archiving.status = .archiving
        mirror.apply(.projects([archiving]))
        #expect(mirror.activeProjects.map(\.id) == ["prj-1"])
        #expect(mirror.isReadOnlyProjectThread("t-lead"))
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 0)
        #expect(!mirror.isProjectBusy(projectId: "prj-1"))
        #expect(mirror.totalUnreadCount == 0)

        // 归档后项目话题不再计入总未读，也不再作为活跃项目展示
        var archived = project
        archived.status = .archived
        archived.archivedAt = baseDate.addingTimeInterval(10)
        mirror.apply(.projects([archived]))
        #expect(mirror.activeProjects.isEmpty)
        #expect(mirror.archivedProjects.map(\.id) == ["prj-1"])
        #expect(mirror.totalUnreadCount == 0)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 0)
        #expect(mirror.isReadOnlyProjectThread("t-lead"))

        // 关闭话题从开放列表移除后，总未读同样不残留
        mirror.apply(.projects([project]))
        #expect(mirror.totalUnreadCount == 2)
        mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-lead"])))
        #expect(mirror.totalUnreadCount == 1)
        #expect(mirror.unreadCount(for: "t-lead") == 0)
    }

    @Test("长期 Lead 仅在项目话题有未读时，私聊未读/忙闲/切换列表与项目话题彻底隔离")
    func isolatesProjectThreadsFromPrivateBotViews() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lead", isLead: true)
        let project = makeProject("prj-1", leadBotId: "lead")
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([project]))
        let privateThread = makeThread("lead", botId: "lead", kind: .default)
        let projectThread = makeThread("t-lead", botId: "lead", projectId: "prj-1")
        mirror.apply(.threads(ThreadDelta(upserted: [privateThread, projectThread], removedIds: [])))
        mirror.apply(.readCursors(["lead": baseDate, "t-lead": baseDate]))
        mirror.apply(.tasks([task("p1", bot: "lead", thread: "t-lead", at: 1)]))
        mirror.apply(.threadStatuses(["t-lead": BotRuntimeStatus(state: .blocked)]))

        #expect(mirror.unreadCount(forBot: lead) == 0)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 1)
        #expect(mirror.totalUnreadCount == 1)
        #expect(mirror.threads(for: lead.id).map(\.id) == ["lead"])
        #expect(mirror.openThreads(for: lead.id).map(\.id) == ["lead"])
        #expect(mirror.switchItems(for: lead).map(\.thread.id) == ["lead"])
        #expect(!mirror.isBotBusy(lead))
        #expect(mirror.isProjectBusy(projectId: "prj-1"))
        #expect(mirror.switchingAgentEndsConversation(lead))
        // 项目归档中 / 已归档时不允许在话题上新建
        var archived = project
        archived.status = .archived
        mirror.apply(.projects([archived]))
        #expect(!mirror.shouldStartNewThread(from: "t-lead"))
        #expect(mirror.shouldStartNewThread(from: "lead"))
    }

    @Test("长期 Bot 的项目话题子代理不影响私聊头像徽标、忙闲判定与列表摘要")
    func projectThreadSubagentsDoNotLeakIntoPrivateViews() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lead", isLead: true)
        let project = makeProject("prj-1", leadBotId: "lead")
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([project]))
        let privateThread = makeThread("lead", botId: "lead", kind: .default)
        let projectThread = makeThread("t-lead", botId: "lead", projectId: "prj-1")
        mirror.apply(.threads(ThreadDelta(upserted: [privateThread, projectThread], removedIds: [])))
        mirror.apply(.tasks([task("p1", bot: "lead", thread: "t-lead", at: 1)]))
        mirror.apply(.threadStatuses(["lead": BotRuntimeStatus(state: .idle)]))
        let blocked = SubagentTerminalInfo(
            name: "sub-blocked",
            agentId: "codex",
            cwd: "/tmp",
            isLive: true,
            status: BotRuntimeStatus(
                state: .blocked,
                blocked: BotBlockedPrompt(kind: .permission, message: "确认部署")
            )
        )
        let working = SubagentTerminalInfo(
            name: "sub-working",
            agentId: "codex",
            cwd: "/tmp",
            isLive: true,
            status: BotRuntimeStatus(state: .working, message: "正在写代码")
        )
        mirror.apply(.subagents(["t-lead": [blocked, working]]))

        // 私聊视角完全隔离：徽标仍为空闲，不忙，摘要不显示子代理文案
        #expect(mirror.listBadgeState(for: lead) == .idle)
        #expect(!mirror.isBotBusy(lead))
        #expect(!mirror.isWaitingForUser(threadId: "t-lead"))
        #expect(ConversationPreview.subtitle(for: lead, mirror: mirror) == "")
        // 项目话题仍按子代理状态展示
        let row = mirror.projectHomeRows(projectId: "prj-1").first { $0.id == "t-lead" }
        #expect(row?.statusLevel == .waitingConfirmation)
        #expect(row?.statusText == L("子代理等你确认：确认部署", "Subagent needs input: 确认部署"))
        #expect(mirror.isProjectBusy(projectId: "prj-1"))
    }

    @Test("快照缓存往返保留 projects")
    func snapshotRoundTripKeepsProjects() {
        let mirror = EngineMirror()
        let project = makeProject()
        mirror.apply(.projects([project]))
        let restored = EngineMirror()
        for event in mirror.snapshot().events { restored.apply(event) }
        #expect(restored.projects == [project])
    }

    // MARK: - 项目概览项目级计数与列表副标题

    /// 构造带回复的已完成任务
    private func replyTask(_ id: String, bot: String, thread: String, at seconds: TimeInterval, text: String) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: "prompt-\(id)", threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.status = .completed
        task.reply = TaskReply(text: text, createdAt: baseDate.addingTimeInterval(seconds + 1))
        return task
    }

    /// 构造仅有用户提示的任务（可选内部唤醒或仍在进行中）
    private func promptTask(
        _ id: String,
        bot: String,
        thread: String,
        at seconds: TimeInterval,
        prompt: String,
        isWake: Bool = false,
        pending: Bool = false
    ) -> DispatchTask {
        DispatchTask(
            id: id, botId: bot, botName: bot, prompt: prompt,
            senderBotId: isWake ? bot : nil,
            threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds),
            status: pending ? .running : .completed
        )
    }

    @Test("ProjectOverview 按项目状态汇总开放话题数、等你确认与工作中话题数，过滤空话题与系统后台话题")
    func projectOverviewCountsThreadsByStatus() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Role", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        let project = makeProject("prj-1", leadBotId: "lead")
        mirror.apply(.projects([project]))

        let waiting = makeThread("t-waiting", botId: "role", projectId: "prj-1", lastActiveAt: 1)
        let working = makeThread("t-working", botId: "role", projectId: "prj-1", lastActiveAt: 2)
        let idle = makeThread("t-idle", botId: "lead", projectId: "prj-1", lastActiveAt: 3)
        let empty = makeThread("t-empty", botId: "role", projectId: "prj-1", lastActiveAt: 4)
        let schedule = makeThread("t-schedule", botId: "role", projectId: "prj-1", kind: .schedule, lastActiveAt: 5)
        let closed = BotThread(id: "t-closed", botId: "role", projectId: "prj-1", title: "closed", status: .closed)
        mirror.apply(.threads(ThreadDelta(
            upserted: [waiting, working, idle, empty, schedule, closed], removedIds: []
        )))
        mirror.apply(.tasks([
            replyTask("w", bot: "role", thread: "t-waiting", at: 1, text: "阻塞旧回复"),
            promptTask("p", bot: "role", thread: "t-working", at: 2, prompt: "进行中", pending: true),
            replyTask("i", bot: "lead", thread: "t-idle", at: 3, text: "空闲回复"),
            replyTask("s", bot: "role", thread: "t-schedule", at: 5, text: "定时任务回复")
        ]))
        mirror.apply(.threadStatuses([
            "t-waiting": BotRuntimeStatus(state: .blocked, message: "等待确认授权"),
            "t-working": BotRuntimeStatus(state: .working)
        ]))

        // 活跃项目：只统计开放且有消息的非系统后台会话（项目定时会话为普通可见项目会话，计入统计）
        let active = mirror.projectOverview(projectId: "prj-1")!
        #expect(active.openThreadCount == 4)
        #expect(active.waitingConfirmationCount == 1)
        #expect(active.workingThreadCount == 1)
        let subtitle = ProjectSubtitle.secondaryForOverview(active)
        #expect(subtitle == L("1 个等你确认 · 1 个工作中", "1 needs input · 1 working"))
        // 项目列表副标题不含任何单会话动态
        #expect(!subtitle.contains("阻塞旧回复") && !subtitle.contains("空闲回复"))

        // 归档中：保留开放话题数，等你确认与工作中清零
        var archivingProject = project
        archivingProject.status = .archiving
        mirror.apply(.projects([archivingProject]))
        let archiving = mirror.projectOverview(projectId: "prj-1")!
        #expect(archiving.openThreadCount == 4)
        #expect(archiving.waitingConfirmationCount == 0)
        #expect(archiving.workingThreadCount == 0)
        #expect(ProjectSubtitle.secondaryForOverview(archiving) == L("正在归档", "Archiving"))

        // 已归档：全部计数清零
        var archivedProject = project
        archivedProject.status = .archived
        archivedProject.archivedAt = baseDate.addingTimeInterval(10)
        mirror.apply(.projects([archivedProject]))
        let archived = mirror.projectOverview(projectId: "prj-1")!
        #expect(archived.openThreadCount == 0)
        #expect(archived.waitingConfirmationCount == 0)
        #expect(archived.workingThreadCount == 0)
        #expect(ProjectSubtitle.secondaryForArchived(archived) == L("2 位成员", "2 members"))
    }

    @Test("ProjectSubtitle 第二行只展示项目级汇总，覆盖全部文案分支")
    func projectSubtitleSecondLineBranches() {
        let active = makeProject("prj-1", leadBotId: "lead")
        func overview(
            status: ProjectStatus = .active,
            open: Int,
            waiting: Int = 0,
            working: Int = 0,
            members: Int = 2
        ) -> ProjectOverview {
            var project = active
            project.status = status
            return ProjectOverview(
                project: project, leadName: "Lumi", memberCount: members,
                isBusy: working > 0, unreadCount: 0,
                openThreadCount: open, waitingConfirmationCount: waiting, workingThreadCount: working
            )
        }

        // 归档中优先于一切计数
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(status: .archiving, open: 2, waiting: 1, working: 1))
                == L("正在归档", "Archiving")
        )
        // 等你确认与工作中并存
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(open: 2, waiting: 1, working: 1))
                == L("1 个等你确认 · 1 个工作中", "1 needs input · 1 working")
        )
        // 仅等你确认：有额外普通话题 / 全部话题都在等你确认
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(open: 3, waiting: 1))
                == L("3 个会话 · 1 个等你确认", "3 sessions · 1 needs input")
        )
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(open: 2, waiting: 2))
                == L("2 个等你确认", "2 needs input")
        )
        // 仅工作中：有额外普通话题 / 全部话题都在工作中
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(open: 4, working: 1))
                == L("4 个会话 · 1 个工作中", "4 sessions · 1 working")
        )
        #expect(
            ProjectSubtitle.secondaryForOverview(overview(open: 1, working: 1))
                == L("1 个工作中", "1 working")
        )
        // 仅开放话题：单复数
        #expect(ProjectSubtitle.secondaryForOverview(overview(open: 1)) == L("1 个会话", "1 session"))
        #expect(ProjectSubtitle.secondaryForOverview(overview(open: 3)) == L("3 个会话", "3 sessions"))
        // 空项目
        #expect(ProjectSubtitle.secondaryForOverview(overview(open: 0)) == L("暂无会话", "No sessions yet"))
        // 已归档第二行固定显示成员数，不展示任何单会话动态
        #expect(
            ProjectSubtitle.secondaryForArchived(overview(status: .archived, open: 3, waiting: 1, working: 1, members: 4))
                == L("4 位成员", "4 members")
        )

        // 省略计数时默认全部为 0
        let defaults = ProjectOverview(
            project: active, leadName: nil, memberCount: 1, isBusy: false, unreadCount: 0
        )
        #expect(defaults.openThreadCount == 0)
        #expect(defaults.waitingConfirmationCount == 0)
        #expect(defaults.workingThreadCount == 0)
        #expect(ProjectSubtitle.secondaryForOverview(defaults) == L("暂无会话", "No sessions yet"))
    }
}

private extension EngineRequest {
    /// 测试用：解出请求方法名
    var encodedMethod: String {
        switch self {
        case .createProject: return "createProject"
        case .updateProject: return "updateProject"
        case .inviteProjectMember: return "inviteProjectMember"
        case .removeProjectMember: return "removeProjectMember"
        case .archiveProject: return "archiveProject"
        case .createThread: return "createThread"
        case .reopenThread: return "reopenThread"
        case .listClosedThreads: return "listClosedThreads"
        default: return ""
        }
    }
}
