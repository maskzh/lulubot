import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("项目独立窗口状态：初始选中、顺延、草稿清理与多窗路由")
struct ProjectWindowStateTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String, projectId: String? = nil, isLead: Bool = false) -> Bot {
        Bot(
            id: id,
            name: id,
            agentId: "codex",
            workspacePath: "/tmp/\(id)",
            createdAt: baseDate,
            isLead: isLead,
            projectId: projectId
        )
    }

    private func makeProject(_ id: String, leadBotId: String) -> Project {
        Project(id: id, name: id, leadBotId: leadBotId, status: .active, createdAt: baseDate)
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String,
        lastActiveAt seconds: TimeInterval,
        status: ThreadStatus = .open
    ) -> BotThread {
        BotThread(
            id: id,
            botId: botId,
            projectId: projectId,
            title: id,
            kind: .user,
            status: status,
            lastActiveAt: baseDate.addingTimeInterval(seconds)
        )
    }

    private func completedTask(_ id: String, botId: String, threadId: String) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: botId, botName: botId, prompt: id, threadId: threadId, createdAt: baseDate
        )
        task.status = .completed
        task.reply = TaskReply(text: "回复", createdAt: baseDate)
        return task
    }

    private func makeSession() -> EngineSession {
        EngineSession(
            client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-project-window-\(UUID().uuidString).sock"), kind: .mobile)
        )
    }

    private func seed(_ session: EngineSession) {
        let mirror = session.mirror
        mirror.apply(.bots([makeBot("lead", isLead: true), makeBot("role", projectId: "prj-1")]))
        mirror.apply(.projects([makeProject("prj-1", leadBotId: "lead")]))
        mirror.apply(.threads(ThreadDelta(upserted: [
            makeThread("t-old", botId: "lead", projectId: "prj-1", lastActiveAt: 10),
            makeThread("t-new", botId: "role", projectId: "prj-1", lastActiveAt: 20),
        ], removedIds: [])))
        mirror.apply(.tasks([
            completedTask("task-old", botId: "lead", threadId: "t-old"),
            completedTask("task-new", botId: "role", threadId: "t-new"),
        ]))
    }

    @Test("未指定初始会话时自动选中 projectHomeRows 首条开放会话，空项目为 nil")
    func selectsFirstOpenSessionByDefault() {
        let session = makeSession()
        seed(session)
        let ref = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let state = ProjectWindowState(projectRef: ref)
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == "t-new")
        #expect(state.selectedConversationRef == ConversationRef(serverId: "local", conversationId: "t-new"))
        #expect(state.windowKey == "project|local|prj-1")
        #expect(ProjectWindowState.isProjectWindowKey(state.windowKey))

        let emptyProject = ProjectWindowState(projectRef: ProjectHomeRef(serverId: "local", projectId: "prj-empty"))
        emptyProject.sync(with: session.mirror, session: session)
        #expect(emptyProject.selectedThreadId == nil)
    }

    @Test("指定初始会话时选中该会话；初始会话失效时顺延首条开放会话")
    func keepsInitialThreadThenFallsBack() {
        let session = makeSession()
        seed(session)
        let ref = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let state = ProjectWindowState(projectRef: ref, initialThreadId: "t-old")
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == "t-old")

        let missing = ProjectWindowState(projectRef: ref, initialThreadId: "t-missing")
        missing.sync(with: session.mirror, session: session)
        #expect(missing.selectedThreadId == "t-new")
    }

    @Test("正在查看的会话被关闭或删除时顺延下一条开放会话，全部关闭后置 nil")
    func advancesWhenViewedSessionCloses() {
        let session = makeSession()
        seed(session)
        let ref = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let state = ProjectWindowState(projectRef: ref)
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == "t-new")

        session.mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-new"])))
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == "t-old")

        session.mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-old"])))
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == nil)
    }

    @Test("切换会话与关闭窗口都会清理本窗口未发送的草稿会话")
    func discardsUnsentDraftsOnSwitchAndClose() throws {
        let session = makeSession()
        seed(session)
        let ref = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let state = ProjectWindowState(projectRef: ref)
        state.sync(with: session.mirror, session: session)

        let firstDraft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        state.adoptDraft(firstDraft, session: session)
        #expect(state.selectedThreadId == firstDraft.id)
        #expect(session.mirror.isDraftThread(firstDraft.id))

        state.selectThread("t-new", session: session)
        #expect(state.selectedThreadId == "t-new")
        #expect(!session.mirror.isDraftThread(firstDraft.id))

        let secondDraft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        state.adoptDraft(secondDraft, session: session)
        state.close(session: session)
        #expect(state.selectedThreadId == nil)
        #expect(!session.mirror.isDraftThread(secondDraft.id))
    }

    @Test("草稿转正只更新查看该草稿的窗口，不串扰其他项目窗口")
    func draftPromotionRoutesToOriginatingWindowOnly() throws {
        let session = makeSession()
        let mirror = session.mirror
        mirror.apply(.bots([
            makeBot("lead-a", isLead: true),
            makeBot("role-a", projectId: "prj-a"),
            makeBot("lead-b", isLead: true),
        ]))
        mirror.apply(.projects([
            makeProject("prj-a", leadBotId: "lead-a"),
            makeProject("prj-b", leadBotId: "lead-b"),
        ]))
        mirror.apply(.threads(ThreadDelta(upserted: [
            makeThread("t-a", botId: "lead-a", projectId: "prj-a", lastActiveAt: 10),
            makeThread("t-b", botId: "lead-b", projectId: "prj-b", lastActiveAt: 10),
        ], removedIds: [])))
        mirror.apply(.tasks([
            completedTask("task-a", botId: "lead-a", threadId: "t-a"),
            completedTask("task-b", botId: "lead-b", threadId: "t-b"),
        ]))

        let windowA = ProjectWindowState(projectRef: ProjectHomeRef(serverId: "local", projectId: "prj-a"))
        let windowB = ProjectWindowState(projectRef: ProjectHomeRef(serverId: "local", projectId: "prj-b"))
        windowA.sync(with: mirror, session: session)
        windowB.sync(with: mirror, session: session)

        let draftA = try #require(session.beginProjectDraft(projectId: "prj-a", botId: "lead-a"))
        let draftB = try #require(session.beginProjectDraft(projectId: "prj-b", botId: "lead-b"))
        windowA.adoptDraft(draftA, session: session)
        windowB.adoptDraft(draftB, session: session)
        #expect(windowA.selectedThreadId == draftA.id)
        #expect(windowB.selectedThreadId == draftB.id)

        let createdA = makeThread("t-a-real", botId: "lead-a", projectId: "prj-a", lastActiveAt: 30)
        mirror.apply(.threads(ThreadDelta(upserted: [createdA], removedIds: [])))
        mirror.discardDraftThread(id: draftA.id)
        windowA.handleDraftPromoted(draftId: draftA.id, threadId: createdA.id)
        #expect(windowA.selectedThreadId == createdA.id)
        #expect(windowB.selectedThreadId == draftB.id)
        #expect(mirror.isDraftThread(draftB.id))

        // 窗口 A 的新会话不会被后续同步误判失效（开放会话无任务也保持选中）
        windowA.sync(with: mirror, session: session)
        #expect(windowA.selectedThreadId == createdA.id)
    }

    @Test("项目独立窗口列表在开放会话前展示本地草稿会话")
    func windowRowsIncludeLocalDraftsFirst() throws {
        let session = makeSession()
        seed(session)
        let draft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        let rows = session.mirror.projectWindowRows(projectId: "prj-1")
        #expect(rows.first?.id == draft.id)
        #expect(rows.first?.thread.isDraft == true)
        #expect(rows.dropFirst().map(\.id) == ["t-new", "t-old"])
        #expect(rows.first?.statusText == L("新会话", "New Session"))
        #expect(rows.first?.detailText == L("尚未发送", "Not sent yet"))
    }

    @Test("项目被移除时清空选中并丢弃未发送草稿")
    func projectRemovalClearsSelectionAndDrafts() throws {
        let session = makeSession()
        seed(session)
        let ref = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let state = ProjectWindowState(projectRef: ref)
        state.sync(with: session.mirror, session: session)
        let draft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        state.adoptDraft(draft, session: session)

        session.mirror.apply(.projects([]))
        state.sync(with: session.mirror, session: session)
        #expect(state.selectedThreadId == nil)
        #expect(!session.mirror.isDraftThread(draft.id))
    }

    @Test("项目会话关闭时按项目内排序顺延到下一条开放会话，主窗口离开草稿不误删独立窗口草稿")
    func closingSessionAdvancesToNextOpenAndKeepsWindowDraft() throws {
        let session = makeSession()
        seed(session)
        let windowRef = ProjectHomeRef(serverId: "local", projectId: "prj-1")
        let windowState = ProjectWindowState(projectRef: windowRef)
        windowState.sync(with: session.mirror, session: session)
        let windowDraft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        windowState.adoptDraft(windowDraft, session: session)

        // 侧栏项目会话树行包含独立窗口草稿 + 开放会话
        let rows = session.mirror.projectWindowRows(projectId: "prj-1")
        #expect(rows.first?.id == windowDraft.id)
        #expect(rows.dropFirst().map(\.id) == ["t-new", "t-old"])

        // 主窗口切换到同项目另一条开放会话：清理主窗口自己持有的草稿，独立窗口草稿保留
        let mainDraft = try #require(session.beginProjectDraft(projectId: "prj-1", botId: "lead"))
        session.discardOwnedDraftOnLeave(
            from: mainDraft.id,
            to: "t-new",
            ownedByOtherWindows: Set([windowDraft.id])
        )
        #expect(!session.mirror.isDraftThread(mainDraft.id))
        #expect(session.mirror.isDraftThread(windowDraft.id))

        // 正在查看的开放会话关闭后顺延到下一条开放会话，全部关闭后置 nil
        let fallback = ProjectWindowState(projectRef: windowRef, initialThreadId: "t-new")
        fallback.sync(with: session.mirror, session: session)
        session.mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-new"])))
        fallback.sync(with: session.mirror, session: session)
        #expect(fallback.selectedThreadId == "t-old")
        session.mirror.apply(.threads(ThreadDelta(upserted: [], removedIds: ["t-old"])))
        fallback.sync(with: session.mirror, session: session)
        #expect(fallback.selectedThreadId == nil)
    }
}
