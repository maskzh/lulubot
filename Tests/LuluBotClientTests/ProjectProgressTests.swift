import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("Project Progress 卡片摘要、续聊目标、未读与导航栈")
struct ProjectProgressTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String, name: String? = nil, projectId: String? = nil, isLead: Bool = false) -> Bot {
        Bot(id: id, name: name ?? id, agentId: "codex", workspacePath: "/tmp/\(id)", createdAt: baseDate, isLead: isLead, projectId: projectId)
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String? = nil,
        kind: ThreadKind = .user,
        lastActiveAt seconds: TimeInterval = 0
    ) -> BotThread {
        BotThread(id: id, botId: botId, projectId: projectId, title: id, kind: kind, lastActiveAt: baseDate.addingTimeInterval(seconds))
    }

    private func task(_ id: String, bot: String, thread: String, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, threadId: thread,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.status = .completed
        task.reply = TaskReply(text: "reply", createdAt: baseDate.addingTimeInterval(seconds + 1))
        return task
    }

    @Test("BoardCard 容错解码 note 与 RFC3339 updatedAt")
    func decodesNoteAndUpdatedAt() throws {
        let json = Data(#"""
        {"projectId":"prj-1","cards":[
          {"id":"c-1","rev":2,"title":"卡片","status":"done","ownerBotId":"lead",
           "result":"已完成结果","note":"旧说明","updatedAt":"2026-12-26T09:30:00.500Z","artifacts":[]},
          {"id":"c-2","rev":1,"title":"无派生字段","status":"todo","ownerBotId":"lead"}
        ]}
        """#.utf8)
        let board = try EngineProtocol.decode(ProjectBoardSummary.self, from: json)
        #expect(board.cards.count == 2)
        #expect(board.cards[0].note == "旧说明")
        #expect(board.cards[0].updatedAt == RFC3339DateCodec.parse("2026-12-26T09:30:00.500Z"))
        #expect(board.cards[1].note == nil)
        #expect(board.cards[1].updatedAt == nil)
    }

    @Test("displaySummary 单一摘要规则：完成优先 result 回退 note，其余取 note 并过滤空白与重复标题")
    func displaySummaryRules() {
        let doneWithResult = BoardCard(
            id: "c-1", title: "标题", status: .done, ownerBotId: "lead",
            result: "  完成结果  ", note: "说明"
        )
        #expect(doneWithResult.displaySummary == "完成结果")

        let doneFallbackNote = BoardCard(
            id: "c-2", title: "标题", status: .done, ownerBotId: "lead",
            result: "  \n ", note: "  说明  "
        )
        #expect(doneFallbackNote.displaySummary == "说明")

        let doingWithResultOnly = BoardCard(
            id: "c-3", title: "标题", status: .doing, ownerBotId: "lead", result: "不应展示"
        )
        #expect(doingWithResultOnly.displaySummary == nil)

        let todoWithNote = BoardCard(
            id: "c-4", title: "标题", status: .todo, ownerBotId: "lead", note: "进展说明"
        )
        #expect(todoWithNote.displaySummary == "进展说明")

        let blankNote = BoardCard(id: "c-5", title: "标题", status: .blocked, ownerBotId: "lead", note: "   ")
        #expect(blankNote.displaySummary == nil)

        let sameAsTitle = BoardCard(id: "c-6", title: "写文档", status: .doing, ownerBotId: "lead", note: "  写文档  ")
        #expect(sameAsTitle.displaySummary == nil)
    }

    @Test("projectResumeThread 优先最近访问话题并回退 Lead 落点，recordVisitedThread 记录最近访问")
    func resumeThreadPrefersLastVisited() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([
            Project(id: "prj-1", name: "项目", leadBotId: "lead", createdAt: baseDate),
            Project(id: "prj-2", name: "其他", leadBotId: "lead", createdAt: baseDate)
        ], projectBoards: [:]))
        let leadThread = makeThread("t-lead", botId: "lead", projectId: "prj-1", lastActiveAt: 10)
        let roleThread = makeThread("t-role", botId: "role", projectId: "prj-1", lastActiveAt: 20)
        let closedThread = BotThread(id: "t-closed", botId: "role", projectId: "prj-1", title: "closed", status: .closed)
        let otherProjectThread = makeThread("t-other", botId: "role", projectId: "prj-2", lastActiveAt: 30)
        mirror.apply(.threads(ThreadDelta(
            upserted: [leadThread, roleThread, closedThread, otherProjectThread],
            removedIds: []
        )))

        #expect(mirror.projectResumeThread(for: "prj-1", lastVisitedThreadId: "t-role")?.id == "t-role")
        // 最近访问不在本项目、已关闭或为空时回退 Lead 落点
        #expect(mirror.projectResumeThread(for: "prj-1", lastVisitedThreadId: "t-other")?.id == "t-lead")
        #expect(mirror.projectResumeThread(for: "prj-1", lastVisitedThreadId: "t-closed")?.id == "t-lead")
        #expect(mirror.projectResumeThread(for: "prj-1", lastVisitedThreadId: nil)?.id == "t-lead")

        mirror.recordVisitedThread("t-role")
        #expect(mirror.lastVisitedThreadByProject["prj-1"] == "t-role")
        #expect(mirror.projectResumeThread(for: "prj-1")?.id == "t-role")
        // 非项目话题与关闭话题不计入最近访问
        let privateLead = makeThread("lead", botId: "lead", kind: .default)
        mirror.apply(.threads(ThreadDelta(upserted: [privateLead], removedIds: [])))
        mirror.recordVisitedThread("lead")
        #expect(mirror.lastVisitedThreadByProject["prj-1"] == "t-role")
        mirror.recordVisitedThread("t-closed")
        #expect(mirror.lastVisitedThreadByProject["prj-1"] == "t-role")
    }

    @Test("项目总未读与卡片关联话题未读圆点判定")
    func cardUnreadHelpers() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([
            Project(id: "prj-1", name: "项目", leadBotId: "lead", createdAt: baseDate)
        ], projectBoards: [:]))
        let leadThread = makeThread("t-lead", botId: "lead", projectId: "prj-1")
        let roleThread = makeThread("t-role", botId: "role", projectId: "prj-1")
        mirror.apply(.threads(ThreadDelta(upserted: [leadThread, roleThread], removedIds: [])))
        mirror.apply(.readCursors([
            "t-lead": baseDate.addingTimeInterval(100),
            "t-role": baseDate
        ]))
        mirror.apply(.tasks([
            task("a1", bot: "lead", thread: "t-lead", at: 1),
            task("a2", bot: "role", thread: "t-role", at: 2),
            task("a3", bot: "role", thread: "t-role", at: 3)
        ]))
        let unreadCard = BoardCard(id: "c-1", title: "有未读", status: .doing, ownerBotId: "role", threadId: "t-role")
        let readCard = BoardCard(id: "c-2", title: "无未读", status: .todo, ownerBotId: "role", threadId: "t-lead")
        let userCard = BoardCard(id: "c-3", title: "用户卡", status: .todo, ownerBotId: BoardCard.userActorId)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 2)
        #expect(mirror.hasUnread(for: unreadCard, projectId: "prj-1"))
        #expect(!mirror.hasUnread(for: readCard, projectId: "prj-1"))
        #expect(!mirror.hasUnread(for: userCard, projectId: "prj-1"))
    }

    @Test("项目导航栈不变量：项目聊天页紧邻下层恒为进展页，replaceTop 保留三层栈")
    func projectNavigationStackInvariant() {
        let root = "root"
        let progressA = "progress-prj-a"
        let progressB = "progress-prj-b"
        let chatA = "chat-a"
        let chatB = "chat-b"
        let matchesA: (String) -> Bool = { $0 == progressA }

        // 从根页（项目列表 / 搜索 Tab / 深链 / 新建项目）进入项目聊天页：补齐进展页
        #expect(ProjectNavigationStack.stackForProjectConversation(
            chatA, current: [root], root: root, newProgress: progressA, matchesProgress: matchesA
        ) == [root, progressA, chatA])
        // 从项目进展页点卡片或继续对话：直接追加聊天页
        #expect(ProjectNavigationStack.stackForProjectConversation(
            chatA, current: [root, progressA], root: root, newProgress: progressA, matchesProgress: matchesA
        ) == [root, progressA, chatA])
        // 栈中已有同项目进展页时复用并替换其上的旧会话
        #expect(ProjectNavigationStack.stackForProjectConversation(
            chatB, current: [root, progressA, chatA], root: root, newProgress: progressA, matchesProgress: matchesA
        ) == [root, progressA, chatB])
        // 其他项目的进展页不会被复用
        #expect(ProjectNavigationStack.stackForProjectConversation(
            chatA, current: [root, progressB], root: root, newProgress: progressA, matchesProgress: matchesA
        ) == [root, progressA, chatA])

        // 搜索 Tab 栈同样保持三层结构
        let searchRoot = "search-root"
        #expect(ProjectNavigationStack.stackForProjectConversation(
            chatA, current: [searchRoot], root: searchRoot, newProgress: progressA, matchesProgress: matchesA
        ) == [searchRoot, progressA, chatA])

        // 切换话题仅替换栈顶，进展页保留
        #expect(ProjectNavigationStack.replacingTop(in: [root, progressA, chatA], with: chatB) == [root, progressA, chatB])
        #expect(ProjectNavigationStack.replacingTop(in: [root, progressA], with: chatB) == [root, chatB])
        #expect(ProjectNavigationStack.replacingTop(in: [], with: chatB) == [chatB])
    }
}
