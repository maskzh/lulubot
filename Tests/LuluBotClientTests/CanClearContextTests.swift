import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("上拉清空上下文可执行判定")
struct CanClearContextTests {
    private let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")

    private func makeThread(
        _ id: String = "a",
        botId: String = "a",
        projectId: String? = nil,
        kind: ThreadKind = .default,
        session: ThreadSession = ThreadSession()
    ) -> BotThread {
        BotThread(
            id: id,
            botId: botId,
            projectId: projectId,
            title: id,
            kind: kind,
            session: session
        )
    }

    private func makeTask(
        _ id: String,
        status: DispatchTaskStatus,
        at seconds: TimeInterval
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot.id,
            botName: bot.name,
            prompt: id,
            threadId: bot.id,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        return task
    }

    private func makeMirror(
        threads: [BotThread],
        tasks: [DispatchTask] = [],
        statuses: [String: BotRuntimeStatus] = [:],
        projects: [Project] = []
    ) -> EngineMirror {
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        if !projects.isEmpty {
            mirror.apply(.projects(projects))
        }
        mirror.apply(.threads(ThreadDelta(upserted: threads, removedIds: [])))
        if !tasks.isEmpty {
            mirror.apply(.tasks(tasks))
        }
        if !statuses.isEmpty {
            mirror.apply(.threadStatuses(statuses))
        }
        return mirror
    }

    @Test("空默认话题不可清空")
    func emptyDefaultThreadDisabled() {
        let mirror = makeMirror(threads: [makeThread()])
        #expect(!mirror.canClearContext(forThread: "a"))
    }

    @Test("有对话的空闲默认话题可清空")
    func idleDefaultThreadWithConversationAllowed() {
        let mirror = makeMirror(
            threads: [makeThread()],
            tasks: [makeTask("t1", status: .completed, at: 1)],
            statuses: ["a": BotRuntimeStatus(state: .idle)]
        )
        #expect(mirror.canClearContext(forThread: "a"))
    }

    @Test("无任务但会话在线或已绑定外部会话的默认话题可清空")
    func onlineOrBoundDefaultThreadAllowed() {
        let onlineMirror = makeMirror(
            threads: [makeThread()],
            statuses: ["a": BotRuntimeStatus(state: .idle)]
        )
        #expect(onlineMirror.canClearContext(forThread: "a"))

        let boundMirror = makeMirror(
            threads: [makeThread(session: ThreadSession(externalId: "ext-1", state: .bound))]
        )
        #expect(boundMirror.canClearContext(forThread: "a"))

        let externalIdMirror = makeMirror(
            threads: [makeThread(session: ThreadSession(externalId: "ext-2", state: .none))]
        )
        #expect(externalIdMirror.canClearContext(forThread: "a"))
    }

    @Test("忙态默认话题不可清空")
    func busyDefaultThreadDisabled() {
        let pendingTaskMirror = makeMirror(
            threads: [makeThread()],
            tasks: [makeTask("t1", status: .running, at: 1)]
        )
        #expect(!pendingTaskMirror.canClearContext(forThread: "a"))

        let workingStatusMirror = makeMirror(
            threads: [makeThread()],
            tasks: [makeTask("t1", status: .completed, at: 1)],
            statuses: ["a": BotRuntimeStatus(state: .working)]
        )
        #expect(!workingStatusMirror.canClearContext(forThread: "a"))
    }

    @Test("刚清空上下文且离线后不可再次清空，再来新消息后恢复")
    func resetThenNewMessageReenables() {
        let mirror = makeMirror(
            threads: [makeThread()],
            tasks: [
                // 与 server 推送一致：新的在前
                makeTask("reset-1", status: .contextReset, at: 2),
                makeTask("t1", status: .completed, at: 1)
            ]
        )
        #expect(!mirror.canClearContext(forThread: "a"))

        mirror.apply(.tasks([
            makeTask("t2", status: .completed, at: 3)
        ]))
        #expect(mirror.canClearContext(forThread: "a"))
    }

    @Test("非默认单聊话题与项目话题不可清空")
    func nonDefaultAndProjectThreadsDisabled() {
        let userThread = makeThread("topic-1", kind: .user)
        let mirror = makeMirror(
            threads: [makeThread(), userThread],
            tasks: [makeTask("t1", status: .completed, at: 1)]
        )
        #expect(!mirror.canClearContext(forThread: "topic-1"))

        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, status: .active)
        let projectThread = makeThread("t-prj", projectId: "prj-1", kind: .user)
        let projectMirror = makeMirror(
            threads: [projectThread],
            tasks: [makeTask("t1", status: .completed, at: 1)],
            projects: [project]
        )
        #expect(!projectMirror.canClearContext(forThread: "t-prj"))

        // 默认话题若归属项目同样不启用
        let projectDefaultMirror = makeMirror(
            threads: [makeThread(projectId: "prj-1", kind: .default)],
            tasks: [makeTask("t1", status: .completed, at: 1)],
            projects: [project]
        )
        #expect(!projectDefaultMirror.canClearContext(forThread: "a"))
    }
}
