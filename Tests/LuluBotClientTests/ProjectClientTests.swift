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

    @Test("createProject 携带 newLead 时嵌套编码 name / agentId / templateBotId，往返解码一致")
    func encodesCreateProjectNewLead() throws {
        let cases: [(NewProjectLead, [String: String])] = [
            (NewProjectLead(name: "负责人", agentId: "codex"), ["name": "负责人", "agentId": "codex"]),
            (NewProjectLead(name: "负责人", templateBotId: "bot-1"), ["name": "负责人", "templateBotId": "bot-1"])
        ]
        for (newLead, expected) in cases {
            let data = try EngineProtocol.encode(EngineRequest.createProject(name: "新项目", newLead: newLead))
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let params = try #require(object["params"] as? [String: Any])
            #expect(params["leadBotId"] == nil)
            #expect(params["newLead"] as? [String: String] == expected)
            guard case .createProject(let name, _, let leadBotId, let decoded) = try EngineProtocol.decode(EngineRequest.self, from: data) else {
                Issue.record("解码方法不符")
                continue
            }
            #expect(name == "新项目")
            #expect(leadBotId == nil)
            #expect(decoded == newLead)
        }
    }

    @Test("项目 RPC 请求与应答、projects 事件与快照字段编解码字节级对齐")
    func encodesProjectRequestsEventsAndSnapshot() throws {
        let cases: [(EngineRequest, String, [String: AnyHashable])] = [
            (.createProject(name: "默认目录"), "createProject", ["name": "默认目录"]),
            (.createProject(name: "新项目", dir: "/tmp/p", leadBotId: "bot-1"), "createProject", ["name": "新项目", "dir": "/tmp/p", "leadBotId": "bot-1"]),
            (.updateProject(projectId: "prj-1", name: "改名", dir: "/tmp/new", leadBotId: "bot-2"), "updateProject", ["projectId": "prj-1", "name": "改名", "dir": "/tmp/new", "leadBotId": "bot-2"]),
            (.inviteProjectMember(projectId: "prj-1", botId: "bot-2"), "inviteProjectMember", ["projectId": "prj-1", "botId": "bot-2"]),
            (.removeProjectMember(projectId: "prj-1", botId: "bot-2"), "removeProjectMember", ["projectId": "prj-1", "botId": "bot-2"]),
            (.archiveProject(projectId: "prj-1", confirm: true), "archiveProject", ["projectId": "prj-1", "confirm": true]),
            (.deleteProject(projectId: "prj-1"), "deleteProject", ["projectId": "prj-1"]),
            (.createThread(botId: "bot-1", title: "话题", projectId: "prj-1"), "createThread", ["botId": "bot-1", "title": "话题", "projectId": "prj-1"])
        ]
        for (request, method, expected) in cases {
            let data = try EngineProtocol.encode(request)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["method"] as? String == method)
            let params = try #require(object["params"] as? [String: Any])
            #expect(Set(params.keys) == Set(expected.keys))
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
        #expect(mirror.projectUnreadCount == 2)
        #expect(mirror.chatUnreadCount == 0)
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
        #expect(mirror.projectUnreadCount == 0)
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
        #expect(mirror.chatUnreadCount == 0)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 1)
        #expect(mirror.projectUnreadCount == 1)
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
        mirror.apply(.schedules([
            BotSchedule(id: "ps-1", botId: "role", projectId: "prj-1", name: "日报", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true, lastStatus: .triggered),
            BotSchedule(id: "ps-2", botId: "role", projectId: "prj-1", name: "周报", kind: .cron(expression: "0 9 * * 1"), prompt: "汇报", enabled: false, lastStatus: .failed(message: "失败")),
            BotSchedule(id: "bs-1", botId: "lead", name: "Bot 级", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true, lastStatus: .failed(message: "不计入")),
        ]))

        // 活跃项目：只统计开放且有消息的非系统后台会话（项目定时会话为普通可见项目会话，计入统计）
        let active = mirror.projectOverview(projectId: "prj-1")!
        #expect(active.openThreadCount == 4)
        #expect(active.waitingConfirmationCount == 1)
        #expect(active.workingThreadCount == 1)
        // headline 取 projectHomeRows 排序后的首条（等你确认优先）
        #expect(active.headline?.thread.id == "t-waiting")
        #expect(active.headline?.statusLevel == .waitingConfirmation)
        // 成员负责人在前
        #expect(active.memberBots.map(\.id) == ["lead", "role"])
        // 定时任务摘要只统计项目定时任务，失败状态复用 lastStatus 判定
        #expect(active.enabledScheduleCount == 1)
        #expect(active.hasFailedSchedule)

        // 归档中：保留开放话题数，等你确认与工作中清零，headline 为空
        var archivingProject = project
        archivingProject.status = .archiving
        mirror.apply(.projects([archivingProject]))
        let archiving = mirror.projectOverview(projectId: "prj-1")!
        #expect(archiving.openThreadCount == 4)
        #expect(archiving.waitingConfirmationCount == 0)
        #expect(archiving.workingThreadCount == 0)
        #expect(archiving.headline == nil)
        #expect(archiving.memberBots.map(\.id) == ["lead", "role"])

        // 已归档：全部计数清零，headline 为空
        var archivedProject = project
        archivedProject.status = .archived
        archivedProject.archivedAt = baseDate.addingTimeInterval(10)
        mirror.apply(.projects([archivedProject]))
        let archived = mirror.projectOverview(projectId: "prj-1")!
        #expect(archived.openThreadCount == 0)
        #expect(archived.waitingConfirmationCount == 0)
        #expect(archived.workingThreadCount == 0)
        #expect(archived.headline == nil)
    }

    @Test("ProjectOverview 默认值、归档副标题与定时任务无失败分支")
    func projectOverviewDefaultsAndArchivedSubtitle() {
        let active = makeProject("prj-1", leadBotId: "lead")
        var archived = active
        archived.status = .archived
        let archivedOverview = ProjectOverview(
            project: archived, leadName: "Lumi", memberCount: 4,
            isBusy: false, unreadCount: 0,
            openThreadCount: 3, waitingConfirmationCount: 1, workingThreadCount: 1
        )
        // 省略计数时默认全部为 0，新字段为空
        let defaults = ProjectOverview(
            project: active, leadName: nil, memberCount: 1, isBusy: false, unreadCount: 0
        )
        #expect(defaults.openThreadCount == 0)
        #expect(defaults.waitingConfirmationCount == 0)
        #expect(defaults.workingThreadCount == 0)
        #expect(defaults.headline == nil)
        #expect(defaults.memberBots.isEmpty)
        #expect(defaults.enabledScheduleCount == 0)
        #expect(!defaults.hasFailedSchedule)

        // 项目定时任务全部正常时 hasFailedSchedule 为 false
        let mirror = EngineMirror()
        let project = makeProject("prj-2", leadBotId: "lead")
        mirror.apply(.bots([makeBot("lead", isLead: true)]))
        mirror.apply(.projects([project]))
        mirror.apply(.schedules([
            BotSchedule(id: "ok", botId: "lead", projectId: "prj-2", name: "正常", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true, lastStatus: .triggered)
        ]))
        let overview = mirror.projectOverview(projectId: "prj-2")!
        #expect(overview.enabledScheduleCount == 1)
        #expect(!overview.hasFailedSchedule)
    }

    @Test("memberBots 与 members 成员顺序一致，且不订阅会话未读与忙态变更")
    func memberBotsMatchesMembersWithoutObservingThreadStatusOrUnread() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        let invited = makeBot("invited")
        let project = makeProject("prj-1", leadBotId: "lead", memberBotIds: ["invited"])
        mirror.apply(.bots([lead, role, invited]))
        mirror.apply(.projects([project]))

        let thread = makeThread("t-lead", botId: "lead", projectId: "prj-1")
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))

        let lightweight = mirror.memberBots(of: "prj-1")
        let full = mirror.members(of: "prj-1")
        #expect(lightweight.map(\.bot.id) == full.map(\.bot.id))
        #expect(lightweight.map(\.role) == full.map(\.role))

        final class FlagBox: @unchecked Sendable {
            var triggered = false
        }
        let flag = FlagBox()
        withObservationTracking {
            _ = mirror.memberBots(of: "prj-1").count
        } onChange: {
            flag.triggered = true
        }
        // 高频会话未读、任务和运行态变更不得触发 memberBots 观察
        mirror.apply(.tasks([task("m1", bot: "lead", thread: "t-lead", at: 10)]))
        mirror.apply(.threadStatuses(["t-lead": BotRuntimeStatus(state: .working)]))
        mirror.apply(.readCursors(["t-lead": baseDate]))
        #expect(!flag.triggered)

        // 成员列表变更应立即触发观察
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "lead", memberBotIds: [])]))
        #expect(flag.triggered)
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
        case .deleteProject: return "deleteProject"
        case .createThread: return "createThread"
        case .reopenThread: return "reopenThread"
        case .listClosedThreads: return "listClosedThreads"
        default: return ""
        }
    }
}
