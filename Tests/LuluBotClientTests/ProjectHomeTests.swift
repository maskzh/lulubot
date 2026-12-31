import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotDesign
@testable import LuluBotKit

@MainActor
@Suite("Step 2 项目主页：协议增量、排序、分页缓存、懒创建与自动重开")
struct ProjectHomeTests {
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

    private func makeProject(
        _ id: String = "prj-1",
        name: String = "项目一",
        leadBotId: String = "lead",
        status: ProjectStatus = .active
    ) -> Project {
        Project(id: id, name: name, leadBotId: leadBotId, status: status, createdAt: baseDate)
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String? = "prj-1",
        title: String? = nil,
        kind: ThreadKind = .user,
        status: ThreadStatus = .open,
        lastActiveAt seconds: TimeInterval = 0,
        dispatchedByBotId: String? = nil
    ) -> BotThread {
        BotThread(
            id: id,
            botId: botId,
            projectId: projectId,
            title: title ?? id,
            kind: kind,
            status: status,
            lastActiveAt: baseDate.addingTimeInterval(seconds),
            dispatchedByBotId: dispatchedByBotId
        )
    }

    private func replyTask(
        _ id: String,
        bot: String,
        thread: String,
        at seconds: TimeInterval,
        text: String
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: "prompt-\(id)", threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.status = .completed
        task.reply = TaskReply(text: text, createdAt: baseDate.addingTimeInterval(seconds + 1))
        return task
    }

    private func pendingTask(_ id: String, bot: String, thread: String, at seconds: TimeInterval) -> DispatchTask {
        DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds), status: .running
        )
    }

    private func threadJSON(id: String, status: String = "open", dispatchedBy: String? = nil) -> String {
        let dispatched = dispatchedBy.map { ",\"dispatchedByBotId\":\"\($0)\"" } ?? ""
        return """
        {"id":"\(id)","botId":"role","projectId":"prj-1","title":"\(id)","kind":"dispatch","status":"\(status)",
         "runDir":"/tmp/\(id)","launchMode":"hosted","agentId":"codex","generation":0,
         "session":{"integration":"codex","externalId":"","state":"none"},"lastActiveAt":"2026-12-26T09:30:00Z",
         "createdAt":"2026-12-26T09:30:00Z","updatedAt":"2026-12-26T09:30:00Z"\(dispatched)}
        """
    }

    // MARK: - 协议增量

    @Test("Thread.dispatchedByBotId 解码，reopenThread / listClosedThreads 请求与 closedThreads 应答编解码")
    func protocolV13AdditiveCodec() throws {
        let withDispatch = try EngineProtocol.decode(
            BotThread.self,
            from: Data(threadJSON(id: "t-dispatch", dispatchedBy: "lead").utf8)
        )
        #expect(withDispatch.dispatchedByBotId == "lead")
        let plain = try EngineProtocol.decode(BotThread.self, from: Data(threadJSON(id: "t-plain").utf8))
        #expect(plain.dispatchedByBotId == nil)
        let encodedThread = try EngineProtocol.encode(plain)
        #expect(!String(decoding: encodedThread, as: UTF8.self).contains("dispatchedByBotId"))

        let reopen = try EngineProtocol.encode(EngineRequest.reopenThread(threadId: "t-1"))
        let reopenObject = try #require(try JSONSerialization.jsonObject(with: reopen) as? [String: Any])
        #expect(reopenObject["method"] as? String == "reopenThread")
        #expect((reopenObject["params"] as? [String: Any])?["threadId"] as? String == "t-1")
        let reopenDecoded = try EngineProtocol.decode(EngineRequest.self, from: reopen)
        guard case .reopenThread(let reopenedId) = reopenDecoded else {
            Issue.record("应解码回 reopenThread")
            return
        }
        #expect(reopenedId == "t-1")

        let list = try EngineProtocol.encode(
            EngineRequest.listClosedThreads(projectId: "prj-1", cursor: "t-9", limit: 2)
        )
        let listObject = try #require(try JSONSerialization.jsonObject(with: list) as? [String: Any])
        #expect(listObject["method"] as? String == "listClosedThreads")
        let listParams = try #require(listObject["params"] as? [String: Any])
        #expect(listParams["projectId"] as? String == "prj-1")
        #expect(listParams["cursor"] as? String == "t-9")
        #expect(listParams["limit"] as? Int == 2)
        let listMinimal = try EngineProtocol.encode(EngineRequest.listClosedThreads(projectId: "prj-1"))
        let minimalParams = try #require(
            (try JSONSerialization.jsonObject(with: listMinimal) as? [String: Any])?["params"] as? [String: Any]
        )
        #expect(minimalParams["cursor"] == nil)
        #expect(minimalParams["limit"] == nil)

        let replyFrame = Data("""
        {"id":3,"result":{"closedThreads":[\(threadJSON(id: "t-1", status: "closed")),\(threadJSON(id: "t-2", status: "closed"))],"nextCursor":"t-2"}}
        """.utf8)
        let inbound = try EngineProtocol.decodeServerFrame(from: replyFrame)
        guard case .frame(.reply(let id, .closedThreads(let threads, let nextCursor))) = inbound else {
            Issue.record("应解码出 closedThreads 分支应答")
            return
        }
        #expect(id == 3)
        #expect(threads.map(\.id) == ["t-1", "t-2"])
        #expect(nextCursor == "t-2")

        let emptyFrame = Data(#"{"id":4,"result":{"closedThreads":[]}}"#.utf8)
        guard case .frame(.reply(_, .closedThreads(let emptyThreads, let emptyCursor))) = try EngineProtocol.decodeServerFrame(from: emptyFrame) else {
            Issue.record("空 closedThreads 应可解码")
            return
        }
        #expect(emptyThreads.isEmpty)
        #expect(emptyCursor == nil)

        let encodedReply = try EngineProtocol.encode(EngineReply.closedThreads(threads, nextCursor: "t-2"))
        let replyObject = try #require(try JSONSerialization.jsonObject(with: encodedReply) as? [String: Any])
        let result = try #require(replyObject["result"] as? [String: Any])
        #expect((result["closedThreads"] as? [[String: Any]])?.count == 2)
        #expect(result["nextCursor"] as? String == "t-2")
    }

    // MARK: - 排序与派单来源

    @Test("项目主页行按等你确认 > 工作中 > 最近活跃排序，派单显示发起方 → 成员，过滤空话题与系统后台话题")
    func projectHomeRowsSortingAndDispatchPrefix() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([makeProject()]))

        let waiting = makeThread("t-waiting", botId: "role", lastActiveAt: 1)
        let working = makeThread("t-working", botId: "role", lastActiveAt: 2)
        let idleNew = makeThread("t-idle-new", botId: "lead", lastActiveAt: 20)
        let idleOld = makeThread("t-idle-old", botId: "role", lastActiveAt: 10)
        let empty = makeThread("t-empty", botId: "role", lastActiveAt: 99)
        let dispatch = makeThread(
            "t-dispatch", botId: "role", title: "派单任务", kind: .dispatch,
            lastActiveAt: 5, dispatchedByBotId: "lead"
        )
        let selfDispatch = makeThread(
            "t-self", botId: "lead", title: "自派", kind: .dispatch,
            lastActiveAt: 6, dispatchedByBotId: "lead"
        )
        let schedule = makeThread("t-schedule", botId: "lead", kind: .schedule, lastActiveAt: 100)
        mirror.apply(.threads(ThreadDelta(
            upserted: [waiting, working, idleNew, idleOld, empty, dispatch, selfDispatch, schedule],
            removedIds: []
        )))
        mirror.apply(.tasks([
            replyTask("w", bot: "role", thread: "t-waiting", at: 1, text: "等待确认旧回复"),
            replyTask("work", bot: "role", thread: "t-working", at: 2, text: "工作中"),
            replyTask("in", bot: "lead", thread: "t-idle-new", at: 20, text: "最新空闲回复"),
            replyTask("io", bot: "role", thread: "t-idle-old", at: 10, text: "旧空闲回复"),
            replyTask("d", bot: "role", thread: "t-dispatch", at: 5, text: "派单回复"),
            replyTask("s", bot: "lead", thread: "t-self", at: 6, text: "自派回复")
        ]))
        mirror.apply(.threadActivities([:]))
        mirror.apply(.tasksChanged(TaskDelta(upserted: [pendingTask("wp", bot: "role", thread: "t-working", at: 2)], removedIds: [])))
        mirror.apply(.threadStatuses([
            "t-waiting": BotRuntimeStatus(state: .blocked, message: "等待确认"),
            "t-working": BotRuntimeStatus(state: .working)
        ]))

        let rows = mirror.projectHomeRows(projectId: "prj-1")
        #expect(rows.map(\.id) == ["t-waiting", "t-working", "t-idle-new", "t-idle-old", "t-self", "t-dispatch"])
        #expect(rows[0].statusLevel == .waitingConfirmation)
        // 阻塞时展示会话上报的阻塞消息
        #expect(rows[0].statusText == "等待确认")
        #expect(rows[1].statusLevel == .working)
        // 工作中无自报状态、工具活动与前台命令时回退「思考中」
        #expect(rows[1].statusText == L("思考中", "Thinking"))
        #expect(rows[2].statusLevel == .idle)
        #expect(rows[2].prefixText == nil)
        #expect(rows[2].detailText == "最新空闲回复")
        #expect(rows[2].previewText == "最新空闲回复")
        // 普通会话（等你确认 / 工作中 / 空闲）第二行均无成员前缀
        #expect(rows[0].prefixText == nil)
        #expect(rows[0].previewText == "等待确认")
        #expect(rows[1].prefixText == nil)
        #expect(rows[1].previewText == "\(L("思考中", "Thinking"))")

        let dispatchRow = rows.first { $0.id == "t-dispatch" }!
        #expect(dispatchRow.prefixText == "Lumi → Claude")
        #expect(dispatchRow.dispatcher?.id == "lead")
        #expect(dispatchRow.bot?.id == "role")
        #expect(dispatchRow.previewText == "Lumi → Claude\(L("：", ": "))派单回复")

        let selfRow = rows.first { $0.id == "t-self" }!
        #expect(selfRow.prefixText == nil)
        #expect(selfRow.previewText == "自派回复")
        #expect(selfRow.dispatcher == nil)
        #expect(!rows.contains { $0.id == "t-empty" || $0.id == "t-schedule" })
        #expect(mirror.hasWaitingConfirmation(projectId: "prj-1"))
    }

    @Test("已完成话题行使用「已完成」状态，仅跨 Bot 派单保留前缀并按分页顺序展示")
    func closedRowsUseClosedStatus() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([makeProject()]))
        let closed = makeThread(
            "t-closed", botId: "role", title: "已完成", kind: .dispatch,
            status: .closed, lastActiveAt: 5, dispatchedByBotId: "lead"
        )
        let closedNormal = makeThread(
            "t-closed-normal", botId: "role", title: "普通完成",
            status: .closed, lastActiveAt: 4
        )
        mirror.applyClosedThreads(
            projectId: "prj-1", threads: [closed, closedNormal], nextCursor: nil, append: false
        )

        let rows = mirror.closedProjectRows(projectId: "prj-1")
        #expect(rows.count == 2)
        #expect(rows[0].isClosed)
        #expect(rows[0].statusLevel == .closed)
        #expect(rows[0].statusText == L("已完成", "Completed"))
        #expect(rows[0].prefixText == "Lumi → Claude")
        #expect(rows[0].previewText == "Lumi → Claude\(L("：", ": "))\(L("已完成", "Completed"))")
        #expect(rows[0].unreadCount == 0)
        // 普通会话已完成时同样不显示前缀
        #expect(rows[1].prefixText == nil)
        #expect(rows[1].previewText == L("已完成", "Completed"))
        // 已关闭话题可从镜像按 id 解析（进入只读聊天页与发送自动重开需要）
        #expect(mirror.thread(id: "t-closed")?.status == .closed)
    }

    @Test("本地草稿会话行第二行无成员前缀")
    func draftRowsHaveNoPrefix() throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-prefix-\(UUID().uuidString).sock"), kind: .mobile))
        session.mirror.apply(.bots([makeBot("role", name: "Claude", projectId: "prj-1")]))
        session.mirror.apply(.projects([makeProject()]))
        let draft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "role"))
        let rows = session.mirror.projectWindowRows(projectId: "prj-1")
        let draftRow = try #require(rows.first { $0.id == draft.id })
        #expect(draftRow.prefixText == nil)
        #expect(draftRow.previewText == L("尚未发送", "Not sent yet"))
    }

    // MARK: - 已关闭分页缓存

    @Test("已关闭缓存支持首页替换、游标续接去重、新关闭插入与重开移除")
    func closedThreadsCacheAppendAndReopen() {
        let mirror = EngineMirror()
        let t1 = makeThread("t-1", botId: "role", status: .closed)
        let t2 = makeThread("t-2", botId: "role", status: .closed)
        let t3 = makeThread("t-3", botId: "role", status: .closed)

        mirror.applyClosedThreads(projectId: "prj-1", threads: [t1], nextCursor: "t-1", append: false)
        #expect(mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-1"])
        #expect(mirror.closedNextCursor(projectId: "prj-1") == "t-1")
        #expect(mirror.hasLoadedClosedThreads(projectId: "prj-1"))

        mirror.applyClosedThreads(projectId: "prj-1", threads: [t1, t2], nextCursor: nil, append: true)
        #expect(mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-1", "t-2"])
        #expect(mirror.closedNextCursor(projectId: "prj-1") == nil)

        // 已加载过已关闭列表时，新关闭的话题插入最前
        mirror.recordClosedThread(t3, projectId: "prj-1")
        #expect(mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-3", "t-1", "t-2"])

        // 重新打开事件（threads upserted）会把话题从已关闭缓存移出
        var reopened = t1
        reopened.status = .open
        mirror.apply(.threads(ThreadDelta(upserted: [reopened], removedIds: [])))
        #expect(mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-3", "t-2"])
        #expect(mirror.threads.map(\.id) == ["t-1"])

        // 未加载过已关闭列表的项目不误插缓存、不误标已加载
        let t4 = makeThread("t-4", botId: "role", projectId: "prj-2", status: .closed)
        mirror.recordClosedThread(t4, projectId: "prj-2")
        #expect(mirror.closedProjectRows(projectId: "prj-2").isEmpty)
        #expect(!mirror.hasLoadedClosedThreads(projectId: "prj-2"))
    }

    @Test("EngineSession 按游标分页拉取已关闭话题并写入镜像缓存")
    func sessionLoadsClosedThreadsWithCursor() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-home-\(UUID().uuidString).sock"), kind: .mobile))
        let t1 = makeThread("t-1", botId: "role", status: .closed)
        let t2 = makeThread("t-2", botId: "role", status: .closed)
        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            switch request {
            case .listClosedThreads(_, let cursor, _):
                if cursor == nil {
                    return .closedThreads([t1], nextCursor: "t-1")
                }
                return .closedThreads([t2], nextCursor: nil)
            default:
                return .ok
            }
        }

        await session.loadClosedThreads(projectId: "prj-1", reset: true, limit: 1)
        #expect(session.mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-1"])
        #expect(session.mirror.closedNextCursor(projectId: "prj-1") == "t-1")
        #expect(session.loadingClosedThreads.isEmpty)

        await session.loadClosedThreads(projectId: "prj-1", reset: false)
        #expect(session.mirror.closedProjectRows(projectId: "prj-1").map(\.id) == ["t-1", "t-2"])
        #expect(session.mirror.closedNextCursor(projectId: "prj-1") == nil)

        #expect(requests.count == 2)
        guard case .listClosedThreads(let firstProject, let firstCursor, let firstLimit) = requests[0],
              case .listClosedThreads(let secondProject, let secondCursor, let secondLimit) = requests[1] else {
            Issue.record("应按 listClosedThreads 请求分页")
            return
        }
        #expect(firstProject == "prj-1")
        #expect(firstCursor == nil)
        #expect(firstLimit == 1)
        #expect(secondProject == "prj-1")
        #expect(secondCursor == "t-1")
        #expect(secondLimit == nil)
    }

    // MARK: - 懒创建状态机

    @Test("懒创建草稿不产生服务端话题；未发送直接丢弃后不留空话题")
    func lazyDraftDiscardLeavesNoEmptyThread() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([makeProject()]))
        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            return .ok
        }

        let draft = session.beginProjectDraft(projectId: "prj-1")
        #expect(draft != nil)
        #expect(draft?.isDraft == true)
        #expect(draft?.projectId == "prj-1")
        #expect(draft?.botId == "lead")
        #expect(session.mirror.threads.isEmpty)
        #expect(session.mirror.projectHomeRows(projectId: "prj-1").isEmpty)
        #expect(session.mirror.thread(id: draft!.id)?.id == draft!.id)
        #expect(session.mirror.target(for: draft!.id)?.bot.id == "lead")

        session.drafts.setPlainText("写到一半放弃", for: draft!.id)
        session.discardDraftThread(threadId: draft!.id)
        #expect(!session.mirror.isDraftThread(draft!.id))
        #expect(session.mirror.threads.isEmpty)
        #expect(!session.drafts.hasContent(for: draft!.id))
        #expect(requests.isEmpty)

        // 归档项目不可开启草稿
        var archived = makeProject()
        archived.status = .archived
        session.mirror.apply(.projects([archived]))
        #expect(session.beginProjectDraft(projectId: "prj-1") == nil)
        #expect(session.toast != nil)
    }

    @Test("懒创建草稿首次发送才 createThread，随后迁移草稿到真实话题并发送")
    func lazyDraftCreatesThreadOnFirstSend() async throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-send-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([makeProject()]))
        let draft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        session.drafts.setPlainText("帮我看下构建", for: draft.id)

        let created = makeThread("t-created", botId: "lead", title: "帮我看下构建")
        var requests: [EngineRequest] = []
        var callbackDraftId: String?
        var callbackThreadId: String?
        session.onDraftThreadCreated = { draftId, thread in
            callbackDraftId = draftId
            callbackThreadId = thread.id
        }
        session.requestInterceptor = { request in
            requests.append(request)
            switch request {
            case .createThread:
                return .thread(created)
            default:
                return .ok
            }
        }

        let sent = await session.submitDraft(to: ChatTarget(bot: lead, thread: draft))
        #expect(sent)
        #expect(requests.count == 2)
        guard case .createThread(let botId, _, _, let projectId) = requests[0],
              case .dispatchUserMessage(let threadId, let prompt, _, _, _, _) = requests[1] else {
            Issue.record("应先 createThread 再 dispatchUserMessage")
            return
        }
        #expect(botId == "lead")
        #expect(projectId == "prj-1")
        #expect(threadId == "t-created")
        #expect(prompt.contains("帮我看下构建"))
        #expect(callbackDraftId == draft.id)
        #expect(callbackThreadId == "t-created")
        #expect(!session.mirror.isDraftThread(draft.id))
        #expect(session.mirror.thread(id: "t-created") != nil)
        #expect(!session.drafts.hasContent(for: draft.id))
        #expect(!session.drafts.hasContent(for: "t-created"))
        #expect(session.sendingConversationIds.isEmpty)
    }

    @Test("懒创建创建话题失败时保留草稿与草稿页状态，不发送消息")
    func lazyDraftCreateFailureKeepsDraft() async throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-fail-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([makeProject()]))
        let draft = try #require(session.beginProjectDraft(projectId: "prj-1"))
        session.drafts.setPlainText("保留内容", for: draft.id)
        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            throw EngineClient.ClientError.failure("服务端拒绝")
        }

        let sent = await session.submitDraft(to: ChatTarget(bot: lead, thread: draft))
        #expect(!sent)
        #expect(requests.count == 1)
        guard case .createThread = requests[0] else {
            Issue.record("首次失败只应尝试 createThread")
            return
        }
        #expect(session.mirror.isDraftThread(draft.id))
        #expect(session.mirror.threads.isEmpty)
        #expect(session.drafts.draft(for: draft.id).segments.plainText == "保留内容")
        #expect(session.sendingConversationIds.isEmpty)
        #expect(session.toast != nil)
    }

    @Test("清理项目草稿时排除项目独立窗口持有的草稿并保留其输入文本")
    func discardDraftThreadsExcludesWindowOwnedDrafts() throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-exclude-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([makeProject()]))
        let mainDraft = try #require(session.beginProjectDraft(projectId: "prj-1"))
        let windowDraft = try #require(session.beginProjectDraft(projectId: "prj-1"))
        session.drafts.setPlainText("主窗口草稿", for: mainDraft.id)
        session.drafts.setPlainText("独立窗口正在写", for: windowDraft.id)

        session.discardDraftThreads(projectId: "prj-1", excluding: [windowDraft.id])

        #expect(!session.mirror.isDraftThread(mainDraft.id))
        #expect(!session.drafts.hasContent(for: mainDraft.id))
        #expect(session.mirror.isDraftThread(windowDraft.id))
        #expect(session.drafts.draft(for: windowDraft.id).segments.plainText == "独立窗口正在写")
    }

    @Test("主窗口离开未发送草稿时丢弃自己持有的草稿，绝不误删项目独立窗口持有的草稿")
    func discardOwnedDraftOnLeaveRespectsWindowDrafts() throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-draft-leave-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([makeProject()]))
        let mainDraft = try #require(session.beginProjectDraft(projectId: "prj-1"))
        let windowDraft = try #require(session.beginProjectDraft(projectId: "prj-1"))
        session.drafts.setPlainText("主窗口草稿", for: mainDraft.id)
        session.drafts.setPlainText("独立窗口正在写", for: windowDraft.id)

        // 回到同一草稿不丢弃
        session.discardOwnedDraftOnLeave(from: mainDraft.id, to: mainDraft.id, ownedByOtherWindows: [windowDraft.id])
        #expect(session.mirror.isDraftThread(mainDraft.id))

        // 项目独立窗口持有的草稿即使主窗口切走也不误删
        session.discardOwnedDraftOnLeave(from: windowDraft.id, to: "t-1", ownedByOtherWindows: [windowDraft.id])
        #expect(session.mirror.isDraftThread(windowDraft.id))
        #expect(session.drafts.draft(for: windowDraft.id).segments.plainText == "独立窗口正在写")

        // 主窗口自己的草稿切到其他会话时清理
        session.discardOwnedDraftOnLeave(from: mainDraft.id, to: "t-1", ownedByOtherWindows: [windowDraft.id])
        #expect(!session.mirror.isDraftThread(mainDraft.id))
        #expect(!session.drafts.hasContent(for: mainDraft.id))
        #expect(session.mirror.isDraftThread(windowDraft.id))
    }

    // MARK: - 已关闭话题发消息自动重开

    @Test("在已关闭话题里发消息先 reopenThread 再发送，并更新开放/已关闭缓存")
    func sendingInClosedThreadReopensFirst() async throws {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-reopen-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        session.mirror.apply(.bots([lead, role]))
        session.mirror.apply(.projects([makeProject()]))
        let closed = makeThread("t-closed", botId: "role", status: .closed)
        session.mirror.applyClosedThreads(projectId: "prj-1", threads: [closed], nextCursor: nil, append: false)
        session.drafts.setPlainText("继续处理", for: closed.id)

        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            switch request {
            case .reopenThread(let threadId):
                var opened = closed
                opened.status = .open
                #expect(threadId == closed.id)
                return .thread(opened)
            default:
                return .ok
            }
        }

        let sent = await session.submitDraft(to: ChatTarget(bot: role, thread: closed))
        #expect(sent)
        #expect(requests.count == 2)
        guard case .reopenThread(let reopenedId) = requests[0],
              case .dispatchUserMessage(let targetId, _, _, _, _, _) = requests[1] else {
            Issue.record("应先 reopenThread 再 dispatchUserMessage")
            return
        }
        #expect(reopenedId == "t-closed")
        #expect(targetId == "t-closed")
        #expect(session.mirror.thread(id: "t-closed")?.isOpen == true)
        #expect(session.mirror.closedProjectRows(projectId: "prj-1").isEmpty)
        #expect(session.mirror.threads.map(\.id) == ["t-closed"])
        #expect(!session.drafts.hasContent(for: "t-closed"))
    }

    @Test("归档项目的已关闭话题发送不重开，保留草稿并提示")
    func sendingInArchivedProjectClosedThreadDoesNotReopen() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-archived-reopen-\(UUID().uuidString).sock"), kind: .mobile))
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        session.mirror.apply(.bots([lead, role]))
        session.mirror.apply(.projects([makeProject(status: .archived)]))
        let closed = makeThread("t-closed", botId: "role", status: .closed)
        session.mirror.applyClosedThreads(projectId: "prj-1", threads: [closed], nextCursor: nil, append: false)
        session.drafts.setPlainText("归档后不可写", for: closed.id)
        var requests: [EngineRequest] = []
        session.requestInterceptor = { request in
            requests.append(request)
            return .ok
        }

        let sent = await session.submitDraft(to: ChatTarget(bot: role, thread: closed))
        #expect(!sent)
        #expect(requests.isEmpty)
        #expect(session.drafts.draft(for: "t-closed").segments.plainText == "归档后不可写")
        #expect(session.toast == L("会话已只读或已关闭，无法发送", "This session is read-only or closed"))
    }

    @Test("reopenThread 成功移出已关闭缓存并写入开放话题，失败提示且保持原状")
    func reopenThreadHelperUpdatesCaches() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-reopen-helper-\(UUID().uuidString).sock"), kind: .mobile))
        let closed = makeThread("t-closed", botId: "role", status: .closed)
        session.mirror.applyClosedThreads(projectId: "prj-1", threads: [closed], nextCursor: nil, append: false)
        var opened = closed
        opened.status = .open
        session.requestInterceptor = { request in
            switch request {
            case .reopenThread(let threadId):
                if threadId != "t-closed" { throw EngineClient.ClientError.failure("会话不存在") }
                return .thread(opened)
            default:
                return .ok
            }
        }

        let reopened = await session.reopenThread(threadId: "t-closed")
        #expect(reopened?.status == .open)
        #expect(session.mirror.closedProjectRows(projectId: "prj-1").isEmpty)
        #expect(session.mirror.threads.map(\.id) == ["t-closed"])

        let missing = await session.reopenThread(threadId: "missing")
        #expect(missing == nil)
        #expect(session.toast?.contains("会话不存在") == true)
    }

    // MARK: - 话题行实时动态文案

    @Test("工作中话题行依次展示自报状态、工具活动、前台命令、离线启动与默认「思考中」")
    func workingRowsShowRealtimeActivity() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.agents([
            ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)
        ]))
        mirror.apply(.projects([makeProject()]))
        let thread = makeThread("t-working", botId: "role", lastActiveAt: 2)
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        mirror.apply(.tasks([
            replyTask("old", bot: "role", thread: "t-working", at: 1, text: "旧回复"),
            pendingTask("pending", bot: "role", thread: "t-working", at: 2)
        ]))

        func row() -> ProjectHomeRow {
            mirror.projectHomeRows(projectId: "prj-1").first { $0.id == "t-working" }!
        }

        // 1. 自报状态优先
        mirror.apply(.threadStatuses(["t-working": BotRuntimeStatus(state: .working, message: "正在写代码")]))
        #expect(row().statusLevel == .working)
        #expect(row().statusText == "正在写代码")
        #expect(row().detailText == "正在写代码")

        // 2. 无自报状态时展示钩子上报的工具活动
        mirror.apply(.threadActivities([
            "t-working": BotActivity(
                botId: "role", kind: .editingFile, detail: "App.swift",
                updatedAt: baseDate.addingTimeInterval(2)
            )
        ]))
        mirror.apply(.threadStatuses(["t-working": BotRuntimeStatus(state: .working)]))
        #expect(row().statusText == L("编辑 App.swift", "Editing App.swift"))

        // 3. 无自报状态与工具活动时展示前台命令
        mirror.apply(.threadActivities([:]))
        mirror.apply(.threadStatuses([
            "t-working": BotRuntimeStatus(state: .working, foregroundCommand: "swift test")
        ]))
        #expect(row().statusText == L("运行 swift test", "Running swift test"))

        // 4. 离线状态下有进行中任务时展示启动 Agent
        mirror.apply(.threadStatuses([:]))
        #expect(row().statusLevel == .working)
        #expect(row().statusText == L("启动 Codex", "Starting Codex"))

        // 5. 无任何动态时回退「思考中」
        mirror.apply(.threadStatuses(["t-working": BotRuntimeStatus(state: .working)]))
        #expect(row().statusText == L("思考中", "Thinking"))
    }

    @Test("等你确认话题行展示阻塞消息、阻塞卡片标题，空时回退「等你确认」")
    func waitingRowsShowBlockingContext() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([makeProject()]))
        let thread = makeThread("t-wait", botId: "role", lastActiveAt: 2)
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        mirror.apply(.tasks([replyTask("old", bot: "role", thread: "t-wait", at: 1, text: "旧回复")]))

        func row() -> ProjectHomeRow {
            mirror.projectHomeRows(projectId: "prj-1").first { $0.id == "t-wait" }!
        }
        func surface(title: String?) -> BotSurface {
            BotSurface(
                id: "s-1", botId: "role", threadId: "t-wait",
                mode: .blocking, status: .active, title: title, components: []
            )
        }

        // 1. 阻塞消息折叠换行与多余空白，且优先于阻塞卡片标题
        mirror.apply(.surfaces([surface(title: "确认部署")]))
        mirror.apply(.threadStatuses([
            "t-wait": BotRuntimeStatus(state: .blocked, message: "等待确认\n\n  授权 ")
        ]))
        #expect(row().statusLevel == .waitingConfirmation)
        #expect(row().statusText == "等待确认 授权")

        // 2. 阻塞消息为空时回退阻塞卡片标题
        mirror.apply(.threadStatuses(["t-wait": BotRuntimeStatus(state: .blocked, message: "   ")]))
        #expect(row().statusText == L("等你确认：确认部署", "Needs Input: 确认部署"))

        // 3. 仅无阻塞消息的阻塞卡片标题也按同样格式展示，并折叠标题换行
        mirror.apply(.surfaces([surface(title: "确认部署\n方案")]))
        mirror.apply(.threadStatuses([:]))
        #expect(row().statusLevel == .waitingConfirmation)
        #expect(row().statusText == L("等你确认：确认部署 方案", "Needs Input: 确认部署 方案"))

        // 4. 卡片标题为空回退「等你确认」
        mirror.apply(.surfaces([surface(title: "   ")]))
        #expect(row().statusText == L("等你确认", "Needs Input"))

        // 5. 阻塞消息与卡片标题都为空回退「等你确认」
        mirror.apply(.surfaces([]))
        mirror.apply(.threadStatuses(["t-wait": BotRuntimeStatus(state: .blocked, message: "\n ")]))
        #expect(row().statusText == L("等你确认", "Needs Input"))
    }

    @Test("空闲话题行摘要折叠换行与连续空白，已完成行同样折叠")
    func idleSummaryCollapsesWhitespace() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([makeProject()]))
        let idleThread = makeThread("t-idle", botId: "lead", lastActiveAt: 10)
        let closedThread = makeThread("t-closed", botId: "lead", status: .closed, lastActiveAt: 5)
        mirror.apply(.threads(ThreadDelta(upserted: [idleThread], removedIds: [])))
        mirror.apply(.tasks([
            replyTask("idle", bot: "lead", thread: "t-idle", at: 9, text: "  第一行\n\n第二行\t 第三行  "),
            replyTask("closed", bot: "lead", thread: "t-closed", at: 4, text: "已\n完成   回复")
        ]))
        mirror.applyClosedThreads(projectId: "prj-1", threads: [closedThread], nextCursor: nil, append: false)

        let idleRow = mirror.projectHomeRows(projectId: "prj-1").first { $0.id == "t-idle" }!
        #expect(idleRow.statusLevel == .idle)
        #expect(idleRow.summary == "第一行 第二行 第三行")
        #expect(idleRow.prefixText == nil)
        #expect(idleRow.detailText == "第一行 第二行 第三行")
        #expect(idleRow.previewText == "第一行 第二行 第三行")

        let closedRow = mirror.closedProjectRows(projectId: "prj-1").first!
        #expect(closedRow.summary == "已 完成 回复")
    }

    // MARK: - 活跃子代理纳入项目话题行

    private func makeSubagent(
        _ name: String = "sub-1",
        state: BotRuntimeState,
        isLive: Bool = true,
        message: String? = nil,
        foregroundCommand: String? = nil,
        blockedMessage: String? = nil,
        turn: Int? = nil
    ) -> SubagentTerminalInfo {
        SubagentTerminalInfo(
            name: name,
            agentId: "codex",
            cwd: "/tmp",
            isLive: isLive,
            status: BotRuntimeStatus(
                state: state,
                blocked: blockedMessage.map { BotBlockedPrompt(kind: .permission, message: $0) },
                message: message,
                turn: turn,
                foregroundCommand: foregroundCommand
            )
        )
    }

    @Test("主 Bot 空闲但存在活跃子代理时项目话题行按等你确认 > 工作中排序并展示摘要，概览与侧栏橙点联动")
    func projectRowsIncludeActiveSubagents() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "Lumi", isLead: true)
        let role = makeBot("role", name: "Claude", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([makeProject()]))

        let threads: [(String, TimeInterval)] = [
            ("t-sub-blocked", 10),
            ("t-sub-blocked-multi", 11),
            ("t-sub-blocked-plain", 12),
            ("t-sub-msg", 20),
            ("t-sub-cmd", 21),
            ("t-sub-start", 22),
            ("t-sub-running", 23),
            ("t-sub-multi", 24),
            ("t-sub-done", 30),
            ("t-sub-offline", 31)
        ]
        mirror.apply(.threads(ThreadDelta(
            upserted: threads.map { makeThread($0.0, botId: "role", lastActiveAt: $0.1) },
            removedIds: []
        )))
        mirror.apply(.tasks(threads.map {
            replyTask("r-\($0.0)", bot: "role", thread: $0.0, at: $0.1, text: "旧回复")
        }))
        mirror.apply(.subagents([
            "t-sub-blocked": [makeSubagent(state: .blocked, blockedMessage: "需要授权\n\n  执行 rm ")],
            "t-sub-blocked-multi": [
                makeSubagent("sub-1", state: .blocked, message: "确认一"),
                makeSubagent("sub-2", state: .blocked, message: "确认二")
            ],
            "t-sub-blocked-plain": [makeSubagent(state: .blocked, blockedMessage: "  ")],
            "t-sub-msg": [makeSubagent(state: .working, message: "正在改代码\n第二行")],
            "t-sub-cmd": [makeSubagent(state: .working, foregroundCommand: "swift test")],
            "t-sub-start": [makeSubagent(state: .idle)],
            "t-sub-running": [makeSubagent(state: .running)],
            "t-sub-multi": [
                makeSubagent("sub-1", state: .working, message: "思考一"),
                makeSubagent("sub-2", state: .running)
            ],
            "t-sub-done": [makeSubagent(state: .idle, turn: 1)],
            "t-sub-offline": [makeSubagent(state: .working, isLive: false, message: "已退出")]
        ]))

        let rows = mirror.projectHomeRows(projectId: "prj-1")
        #expect(rows.map(\.id) == [
            "t-sub-blocked-plain", "t-sub-blocked-multi", "t-sub-blocked",
            "t-sub-multi", "t-sub-running", "t-sub-start", "t-sub-cmd", "t-sub-msg",
            "t-sub-offline", "t-sub-done"
        ])
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })

        #expect(byId["t-sub-blocked"]?.statusLevel == .waitingConfirmation)
        #expect(byId["t-sub-blocked"]?.statusText == L("子代理等你确认：需要授权 执行 rm", "Subagent needs input: 需要授权 执行 rm"))
        #expect(byId["t-sub-blocked-multi"]?.statusLevel == .waitingConfirmation)
        #expect(byId["t-sub-blocked-multi"]?.statusText == L("2 个子代理等你确认", "2 subagents need input"))
        #expect(byId["t-sub-blocked-plain"]?.statusLevel == .waitingConfirmation)
        #expect(byId["t-sub-blocked-plain"]?.statusText == L("子代理等你确认", "Subagent needs input"))

        #expect(byId["t-sub-msg"]?.statusLevel == .working)
        #expect(byId["t-sub-msg"]?.statusText == L("子代理：正在改代码 第二行", "Subagent: 正在改代码 第二行"))
        #expect(byId["t-sub-msg"]?.detailText == L("子代理：正在改代码 第二行", "Subagent: 正在改代码 第二行"))
        #expect(byId["t-sub-cmd"]?.statusLevel == .working)
        #expect(byId["t-sub-cmd"]?.statusText == L("子代理：运行 swift test", "Subagent: Running swift test"))
        #expect(byId["t-sub-start"]?.statusLevel == .working)
        #expect(byId["t-sub-start"]?.statusText == L("子代理：启动中…", "Subagent: Starting…"))
        #expect(byId["t-sub-running"]?.statusLevel == .working)
        #expect(byId["t-sub-running"]?.statusText == L("子代理：运行中", "Subagent: Running"))
        #expect(byId["t-sub-multi"]?.statusLevel == .working)
        #expect(byId["t-sub-multi"]?.statusText == L("2 个子代理工作中", "2 subagents working"))

        // 已完成空闲子代理与离线子代理不算活跃
        #expect(byId["t-sub-done"]?.statusLevel == .idle)
        #expect(byId["t-sub-offline"]?.statusLevel == .idle)

        // 主 Bot 语义保持不变：空闲主 Bot 不因仅子代理工作而显示等你确认 / 忙态
        #expect(!mirror.isWaitingForUser(threadId: "t-sub-blocked"))
        #expect(mirror.isThreadBusy("t-sub-msg"))
        #expect(mirror.isThreadBusy("t-sub-blocked"))
        #expect(!mirror.isThreadBusy("t-sub-done"))
        #expect(!mirror.isThreadBusy("t-sub-offline"))

        // 概览与侧栏橙点同步纳入阻塞子代理
        #expect(mirror.hasWaitingConfirmation(projectId: "prj-1"))
        let overview = mirror.projectOverview(projectId: "prj-1")!
        #expect(overview.waitingConfirmationCount == 3)
        #expect(overview.workingThreadCount == 5)
        // 工作中会话动态最多取前 3 条且都处于工作中
        #expect(overview.workingRows.count == ProjectOverview.maxWorkingRows)
        #expect(overview.workingRows.allSatisfy { $0.statusLevel == .working })
        #expect(overview.openThreadCount == 10)
        #expect(mirror.isProjectBusy(projectId: "prj-1"))

        // 仅剩空闲 / 离线子代理时不再显示橙点
        mirror.apply(.subagents([
            "t-sub-done": [makeSubagent(state: .idle, turn: 1)],
            "t-sub-offline": [makeSubagent(state: .working, isLive: false)]
        ]))
        #expect(!mirror.hasWaitingConfirmation(projectId: "prj-1"))
        #expect(mirror.projectOverview(projectId: "prj-1")?.waitingConfirmationCount == 0)
        #expect(mirror.projectOverview(projectId: "prj-1")?.workingThreadCount == 0)
        #expect(mirror.projectOverview(projectId: "prj-1")?.workingRows.isEmpty == true)
        #expect(!mirror.isProjectBusy(projectId: "prj-1"))
    }
    @Test("已归档项目概览跳过话题派生，历史遗留任务不误报计数")
    func archivedProjectOverviewSkipsThreads() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", name: "负责人", isLead: true)
        let role = makeBot("role", name: "成员", projectId: "prj-archived")
        var project = makeProject("prj-archived", name: "归档项目", leadBotId: "lead")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([project]))
        let thread = makeThread("t-leftover", botId: "role", projectId: "prj-archived", lastActiveAt: 5)
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        mirror.apply(.tasks([
            pendingTask("task-leftover", bot: "role", thread: "t-leftover", at: 5),
            replyTask("reply-leftover", bot: "role", thread: "t-leftover", at: 5, text: "历史回复")
        ]))
        mirror.apply(.threadStatuses(["t-leftover": BotRuntimeStatus(state: .blocked, message: "等你确认")]))
        mirror.apply(.subagents(["t-leftover": [makeSubagent(state: .blocked, blockedMessage: "需要授权")]]))
        mirror.apply(.readCursors(["t-leftover": baseDate.addingTimeInterval(-100)]))

        // 活跃态下遗留任务会正常计入概览
        let active = mirror.projectOverview(projectId: "prj-archived")!
        #expect(active.hasWaitingConfirmation)
        #expect(active.isBusy)
        #expect(active.unreadCount > 0)
        #expect(active.openThreadCount == 1)
        #expect(active.waitingConfirmationCount == 1)
        #expect(active.workingThreadCount == 0)

        project.status = .archived
        mirror.apply(.projects([project]))
        let archived = mirror.projectOverview(projectId: "prj-archived")!
        #expect(archived.leadName == "负责人")
        #expect(archived.memberCount == 2)
        #expect(!archived.hasWaitingConfirmation)
        #expect(!archived.isBusy)
        #expect(archived.unreadCount == 0)
        #expect(archived.openThreadCount == 0)
        #expect(archived.waitingConfirmationCount == 0)
        #expect(archived.workingThreadCount == 0)
        #expect(archived.workingRows.isEmpty)
        // 遗留行仍可从单一数据源读取
        #expect(mirror.projectHomeRows(projectId: "prj-archived").map(\.id) == ["t-leftover"])
    }

}
