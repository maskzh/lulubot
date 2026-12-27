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

        let boardJSON = Data(#"""
        {"projectId":"prj-1","cards":[
          {"id":"c-1","rev":2,"title":"卡片","status":"blocked","ownerBotId":"role-1",
           "threadId":"t-1","result":"等待确认","artifacts":["/tmp/a"]},
          {"id":"c-2","rev":1,"title":"无产物","status":"todo","ownerBotId":"user"}
        ]}
        """#.utf8)
        let board = try EngineProtocol.decode(ProjectBoardSummary.self, from: boardJSON)
        #expect(board.projectId == "prj-1")
        #expect(board.cards.map(\.status) == [.blocked, .todo])
        #expect(board.cards[0].threadId == "t-1")
        #expect(board.cards[0].artifacts == ["/tmp/a"])
        #expect(board.cards[1].artifacts.isEmpty)
        #expect(board.cards[1].threadId == nil)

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
          "projects":[{"id":"prj-1","name":"P","leadBotId":"l","memberBotIds":["m"],"status":"active","createdAt":"2026-12-26T09:30:00Z"}],
          "projectBoards":{"prj-1":{"projectId":"prj-1","cards":[]}}
        }}
        """#.utf8)
        let event = try EngineProtocol.decode(EngineEvent.self, from: eventJSON)
        guard case .projects(let projects, let boards) = event else {
            Issue.record("应解码为 .projects 事件")
            return
        }
        #expect(projects.map(\.id) == ["prj-1"])
        #expect(boards["prj-1"]?.cards.isEmpty == true)

        // 快照含 projects 与 projectBoards，并可通过快照事件往返
        let snapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [], surfaces: [], schedules: [],
            threadStatuses: [:], sessionTitles: [:], threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            projects: [makeProject()],
            projectBoards: ["prj-1": ProjectBoardSummary(projectId: "prj-1", cards: [])]
        )
        let encoded = try EngineProtocol.encode(snapshot)
        let snapshotObject = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect((snapshotObject["projects"] as? [[String: Any]])?.first?["id"] as? String == "prj-1")
        #expect((snapshotObject["projectBoards"] as? [String: Any])?["prj-1"] != nil)
        let decodedSnapshot = try EngineProtocol.decode(EngineSnapshot.self, from: encoded)
        #expect(decodedSnapshot.projects.map(\.id) == ["prj-1"])
        #expect(decodedSnapshot.projectBoards["prj-1"]?.projectId == "prj-1")
    }

    @Test("projects 事件与快照统一整表替换项目与看板摘要，覆盖 2 → 1 → 0")
    func replacesProjectsTable() {
        let mirror = EngineMirror()
        let p1 = makeProject("prj-1", name: "一", leadBotId: "lead")
        let p2 = makeProject("prj-2", name: "二", leadBotId: "lead", status: .archived, archivedAt: baseDate)
        let board1 = ProjectBoardSummary(projectId: "prj-1", cards: [BoardCard(id: "c-1", title: "卡片", ownerBotId: "lead")])

        #expect(mirror.apply(.projects([p1, p2], projectBoards: ["prj-1": board1, "prj-2": ProjectBoardSummary(projectId: "prj-2")])))
        #expect(mirror.projects.map(\.id) == ["prj-1", "prj-2"])
        #expect(mirror.activeProjects.map(\.id) == ["prj-1"])
        #expect(mirror.archivedProjects.map(\.id) == ["prj-2"])

        // 在线事件只带 prj-1：整表替换后旧的 prj-2 与未提及看板不残留
        var renamed = p1
        renamed.name = "一·改名"
        let board2 = ProjectBoardSummary(projectId: "prj-1", cards: [BoardCard(id: "c-1", title: "卡片", status: .doing, ownerBotId: "lead")])
        #expect(mirror.apply(.projects([renamed], projectBoards: ["prj-1": board2])))
        #expect(mirror.projects.map(\.id) == ["prj-1"])
        #expect(mirror.project(id: "prj-1")?.name == "一·改名")
        #expect(mirror.projectBoards.keys.sorted() == ["prj-1"])
        #expect(mirror.projectBoards["prj-1"]?.cards.first?.status == .doing)

        // 空事件清空全部项目与看板
        #expect(mirror.apply(.projects([], projectBoards: [:])))
        #expect(mirror.projects.isEmpty)
        #expect(mirror.projectBoards.isEmpty)
    }

    @Test("长期 Bot 列表严格过滤项目角色，项目成员按 Lead / 项目角色 / 受邀长期角色反查")
    func filtersLongTermBotsAndResolvesMembers() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lead", isLead: true)
        let invited = makeBot("invited", name: "受邀")
        let outsider = makeBot("outsider", name: "局外")
        let role = makeBot("role", name: "项目角色", projectId: "prj-1")
        mirror.apply(.bots([lead, invited, outsider, role]))
        mirror.apply(.projects([makeProject(leadBotId: "lead", memberBotIds: ["invited"])], projectBoards: [:]))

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
        mirror.apply(.projects([roleLeadProject], projectBoards: [:]))
        let second = mirror.project(id: "prj-2")!
        #expect(mirror.members(of: "prj-2").map(\.role) == [.lead])
    }

    @Test("项目内成员话题分组、默认落点与进展清单排序")
    func groupsMemberTopicsAndSortsProgress() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        let invited = makeBot("invited")
        mirror.apply(.bots([lead, role, invited]))
        let project = makeProject("prj-1", leadBotId: "lead", memberBotIds: ["invited"])
        mirror.apply(.projects([project], projectBoards: [:]))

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
        #expect(mirror.projectLandingThread(projectId: "prj-1")?.id == "t-lead")
        #expect(mirror.projectThreads(projectId: "prj-1", botId: "role").first?.id == "role")
        let members = mirror.members(of: "prj-1")
        #expect(members.map(\.bot.id) == ["lead", "role", "invited"])
        #expect(members[0].threads.map(\.thread.id) == ["t-lead"])
        #expect(members[1].threads.map(\.thread.id) == ["role", "t-role"])
        #expect(members[2].threads.map(\.thread.id) == ["t-inv"])

        // 看板卡片按 blocked → doing → todo → done 排序，同状态保持输入顺序
        let cards = [
            BoardCard(id: "c1", title: "done1", status: .done, ownerBotId: "lead"),
            BoardCard(id: "c2", title: "todo1", status: .todo, ownerBotId: "lead"),
            BoardCard(id: "c3", title: "doing1", status: .doing, ownerBotId: "role", threadId: "t-role"),
            BoardCard(id: "c4", title: "blocked1", status: .blocked, ownerBotId: "invited"),
            BoardCard(id: "c5", title: "doing2", status: .doing, ownerBotId: "user")
        ]
        mirror.apply(.projects([project], projectBoards: ["prj-1": ProjectBoardSummary(projectId: "prj-1", cards: cards)]))
        #expect(mirror.projectCards(projectId: "prj-1").map(\.id) == ["c4", "c3", "c5", "c2", "c1"])
        let counts = mirror.projectProgressCounts(projectId: "prj-1")
        #expect(counts.blocked == 1)
        #expect(counts.doing == 2)
        #expect(counts.total == 3)

        // 卡片跳转：绑定话题优先，否则负责人项目话题；用户卡片不跳
        #expect(mirror.projectThreadId(for: cards[2], projectId: "prj-1") == "t-role")
        #expect(mirror.projectThreadId(for: cards[0], projectId: "prj-1") == "t-lead")
        #expect(mirror.projectThreadId(for: cards[4], projectId: "prj-1") == nil)
    }

    @Test("项目汇总忙闲/未读；归档与关闭话题后总未读不残留")
    func summarizesBusyUnreadAndClearsArchivedThreads() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        let project = makeProject("prj-1", leadBotId: "lead")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([project], projectBoards: [:]))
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
        mirror.apply(.projects([archiving], projectBoards: [:]))
        #expect(mirror.activeProjects.map(\.id) == ["prj-1"])
        #expect(mirror.isReadOnlyProjectThread("t-lead"))
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 0)
        #expect(!mirror.isProjectBusy(projectId: "prj-1"))
        #expect(mirror.totalUnreadCount == 0)

        // 归档后项目话题不再计入总未读，也不再作为活跃项目展示
        var archived = project
        archived.status = .archived
        archived.archivedAt = baseDate.addingTimeInterval(10)
        mirror.apply(.projects([archived], projectBoards: [:]))
        #expect(mirror.activeProjects.isEmpty)
        #expect(mirror.archivedProjects.map(\.id) == ["prj-1"])
        #expect(mirror.totalUnreadCount == 0)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 0)
        #expect(mirror.isReadOnlyProjectThread("t-lead"))

        // 关闭话题从开放列表移除后，总未读同样不残留
        mirror.apply(.projects([project], projectBoards: [:]))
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
        mirror.apply(.projects([project], projectBoards: [:]))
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
        mirror.apply(.projects([archived], projectBoards: [:]))
        #expect(!mirror.shouldStartNewTopic(from: "t-lead"))
        #expect(mirror.shouldStartNewTopic(from: "lead"))
    }

    @Test("快照缓存往返保留 projects 与 projectBoards")
    func snapshotRoundTripKeepsProjects() {
        let mirror = EngineMirror()
        let project = makeProject()
        let card = BoardCard(id: "c-1", title: "卡片", status: .doing, ownerBotId: "lead")
        mirror.apply(.projects([project], projectBoards: ["prj-1": ProjectBoardSummary(projectId: "prj-1", cards: [card])]))
        let restored = EngineMirror()
        for event in mirror.snapshot().events { restored.apply(event) }
        #expect(restored.projects == [project])
        #expect(restored.projectBoards["prj-1"]?.cards == [card])
    }

    // MARK: - 项目列表第二行动态摘要

    private let colon = L("：", ": ")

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

    @Test("latestActivityText 按最近活跃倒序取最新消息，不看默认话题置顶")
    func latestActivityPicksMostRecentThread() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Role", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "lead")], projectBoards: [:]))
        let leadDefault = makeThread("lead", botId: "lead", projectId: "prj-1", kind: .default, lastActiveAt: 5)
        let roleThread = makeThread("t-role", botId: "role", projectId: "prj-1", lastActiveAt: 20)
        mirror.apply(.threads(ThreadDelta(upserted: [leadDefault, roleThread], removedIds: [])))
        mirror.apply(.tasks([
            replyTask("old", bot: "lead", thread: "lead", at: 4, text: "旧消息"),
            replyTask("new", bot: "role", thread: "t-role", at: 19, text: "最新回复")
        ]))

        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "Role\(colon)最新回复")
    }

    @Test("latestActivityText 同一活跃时间按话题 id 稳定排序")
    func latestActivityTieBreaksByThreadId() {
        let mirror = EngineMirror()
        let botB = makeBot("bot-b", name: "BotB")
        let botA = makeBot("bot-a", name: "BotA")
        mirror.apply(.bots([botB, botA]))
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "bot-a")], projectBoards: [:]))
        let threadB = makeThread("t-b", botId: "bot-b", projectId: "prj-1", lastActiveAt: 30)
        let threadA = makeThread("t-a", botId: "bot-a", projectId: "prj-1", lastActiveAt: 30)
        mirror.apply(.threads(ThreadDelta(upserted: [threadB, threadA], removedIds: [])))
        mirror.apply(.tasks([
            replyTask("b", bot: "bot-b", thread: "t-b", at: 29, text: "来自B"),
            replyTask("a", bot: "bot-a", thread: "t-a", at: 29, text: "来自A")
        ]))

        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "BotA\(colon)来自A")
    }

    @Test("latestActivityText 跳过内部唤醒提示并折叠换行与连续空白")
    func latestActivitySkipsWakeAndCollapsesWhitespace() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "lead")], projectBoards: [:]))
        let thread = makeThread("t-lead", botId: "lead", projectId: "prj-1", lastActiveAt: 10)
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        // tasks 事件新的在前：唤醒在最新，正式回复在旧一条
        mirror.apply(.tasks([
            promptTask("wake", bot: "lead", thread: "t-lead", at: 9, prompt: "子代理唤醒内部提示", isWake: true),
            replyTask("reply", bot: "lead", thread: "t-lead", at: 8, text: "  第一行\n\n第二行\t 第三行  ")
        ]))

        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "Lumi\(colon)第一行 第二行 第三行")
    }

    @Test("latestActivityText 优先阻塞与有进行中任务的工作中话题，按活跃时间取最近一条")
    func latestActivityPrefersBlockedAndWorking() {
        let mirror = EngineMirror()
        let idleBot = makeBot("idle", name: "Idle")
        let blockedBot = makeBot("blocked", name: "Blocked")
        let workingBot = makeBot("working", name: "Working")
        mirror.apply(.bots([idleBot, blockedBot, workingBot]))
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "idle")], projectBoards: [:]))
        let idleThread = makeThread("t-idle", botId: "idle", projectId: "prj-1", lastActiveAt: 100)
        let blockedThread = makeThread("t-blocked", botId: "blocked", projectId: "prj-1", lastActiveAt: 10)
        let workingThread = makeThread("t-working", botId: "working", projectId: "prj-1", lastActiveAt: 5)
        mirror.apply(.threads(ThreadDelta(
            upserted: [idleThread, blockedThread, workingThread], removedIds: []
        )))
        mirror.apply(.tasks([
            replyTask("idle-msg", bot: "idle", thread: "t-idle", at: 99, text: "空闲消息"),
            replyTask("blocked-old", bot: "blocked", thread: "t-blocked", at: 9, text: "旧回复"),
            promptTask("working-pending", bot: "working", thread: "t-working", at: 4, prompt: "进行中的问题", pending: true)
        ]))
        mirror.apply(.threadStatuses([
            "t-blocked": BotRuntimeStatus(state: .blocked, message: "等待确认授权"),
            "t-working": BotRuntimeStatus(state: .working)
        ]))

        // 阻塞话题比工作中话题更近活跃，即使空闲话题消息更新也优先返回阻塞
        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "Blocked\(colon)等待确认授权")

        // 去掉阻塞后回退到有进行中任务的工作中话题
        mirror.apply(.threadStatuses(["t-working": BotRuntimeStatus(state: .working, message: "正在写代码")]))
        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "Working\(colon)正在写代码")

        // 工作中但没有进行中任务不视为活跃状态，按普通消息取最近活跃的空闲话题
        mirror.apply(.tasks([
            promptTask("working-idle", bot: "working", thread: "t-working", at: 4, prompt: "普通提示", pending: false),
            replyTask("idle-msg", bot: "idle", thread: "t-idle", at: 99, text: "空闲消息")
        ]))
        mirror.apply(.threadStatuses(["t-working": BotRuntimeStatus(state: .working, message: "正在写代码")]))
        #expect(mirror.projectOverview(projectId: "prj-1")?.latestActivityText == "Idle\(colon)空闲消息")
    }

    @Test("latestActivityText 无消息时回退看板最高优先级卡片，再无卡片回退项目目录，空项目为 nil")
    func latestActivityFallsBackToBoardThenDir() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        mirror.apply(.bots([lead]))
        let boardProject = makeProject("prj-board", name: "看板", dir: "/tmp/board", leadBotId: "lead")
        let dirProject = makeProject("prj-dir", name: "目录", dir: "  /tmp/lulu-work  ", leadBotId: "lead")
        let emptyProject = makeProject("prj-empty", name: "空", dir: "   ", leadBotId: "lead")
        mirror.apply(.projects([boardProject, dirProject, emptyProject], projectBoards: [
            "prj-board": ProjectBoardSummary(projectId: "prj-board", cards: [
                BoardCard(id: "c-done", title: "已完成卡", status: .done, ownerBotId: "lead"),
                BoardCard(id: "c-todo", title: "待办卡", status: .todo, ownerBotId: "lead"),
                BoardCard(id: "c-blocked", title: "受阻卡", status: .blocked, ownerBotId: "lead")
            ])
        ]))

        #expect(mirror.projectOverview(projectId: "prj-board")?.latestActivityText == "\(BoardCardStatus.blocked.title)\(colon)受阻卡")
        #expect(mirror.projectOverview(projectId: "prj-dir")?.latestActivityText == "/tmp/lulu-work")
        #expect(mirror.projectOverview(projectId: "prj-empty")?.latestActivityText == nil)

        let dirOverview = mirror.projectOverview(projectId: "prj-dir")!
        #expect(ProjectSubtitle.secondaryForOverview(dirOverview) == "/tmp/lulu-work")
        let emptyOverview = mirror.projectOverview(projectId: "prj-empty")!
        #expect(ProjectSubtitle.secondaryForOverview(emptyOverview) == L("暂无动态", "No activity yet"))
    }

    @Test("ProjectSubtitle 第二行：活跃回退暂无动态，已归档优先动态、回退成员数")
    func projectSubtitleSecondLineRules() {
        let project = makeProject("prj-1", leadBotId: "lead")
        let counts = ProjectProgressCounts(blocked: 0, doing: 0)
        let noActivity = ProjectOverview(
            project: project, leadName: "Lumi", memberCount: 3, progress: counts,
            isBusy: false, unreadCount: 0, latestActivityText: nil
        )
        #expect(noActivity.latestActivityText == nil)
        #expect(ProjectSubtitle.secondaryForOverview(noActivity) == L("暂无动态", "No activity yet"))
        #expect(ProjectSubtitle.secondaryForArchived(noActivity) == L("3 位成员", "3 members"))

        let withActivity = ProjectOverview(
            project: project, leadName: "Lumi", memberCount: 3, progress: counts,
            isBusy: false, unreadCount: 0, latestActivityText: "Lumi\(colon)最新回复"
        )
        #expect(ProjectSubtitle.secondaryForOverview(withActivity) == "Lumi\(colon)最新回复")
        #expect(ProjectSubtitle.secondaryForArchived(withActivity) == "Lumi\(colon)最新回复")

        // 兼容旧构造：省略 latestActivityText 默认为 nil
        let legacy = ProjectOverview(
            project: project, leadName: nil, memberCount: 1, progress: counts, isBusy: false, unreadCount: 0
        )
        #expect(legacy.latestActivityText == nil)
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
        default: return ""
        }
    }
}
