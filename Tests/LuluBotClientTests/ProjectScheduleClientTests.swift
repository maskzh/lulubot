import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("项目定时任务共享派生与未读展示")
struct ProjectScheduleClientTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String, projectId: String? = nil, isLead: Bool = false) -> Bot {
        Bot(
            id: id,
            name: "Bot-\(id)",
            agentId: "codex",
            workspacePath: "/tmp/\(id)",
            createdAt: baseDate,
            isLead: isLead,
            projectId: projectId
        )
    }

    private func makeSchedule(
        _ id: String,
        botId: String,
        projectId: String? = nil,
        enabled: Bool = true,
        lastStatus: ScheduleRunStatus? = nil
    ) -> BotSchedule {
        BotSchedule(
            id: id,
            botId: botId,
            projectId: projectId,
            name: id,
            kind: .cron(expression: "0 9 * * *"),
            prompt: "执行",
            sessionMode: .isolated,
            enabled: enabled,
            lastStatus: lastStatus
        )
    }

    @Test("schedules(for:) 只返回 Bot 级任务，schedules(forProject:) 精准返回本项目任务")
    func schedulesScopeFiltering() {
        let mirror = EngineMirror()
        let a = makeBot("a")
        let b = makeBot("b")
        mirror.apply(.schedules([
            makeSchedule("a-bot", botId: "a"),
            makeSchedule("a-project-1", botId: "a", projectId: "prj-1", lastStatus: .failed(message: "boom")),
            makeSchedule("a-project-2", botId: "a", projectId: "prj-2"),
            makeSchedule("b-bot", botId: "b"),
            makeSchedule("b-project-1", botId: "b", projectId: "prj-1")
        ]))

        #expect(mirror.schedules(for: a).map(\.id) == ["a-bot"])
        #expect(mirror.schedules(for: b).map(\.id) == ["b-bot"])
        #expect(mirror.schedules(forProject: "prj-1").map(\.id) == ["a-project-1", "b-project-1"])
        #expect(mirror.schedules(forProject: "prj-2").map(\.id) == ["a-project-2"])
        #expect(mirror.schedules(forProject: "prj-missing").isEmpty)
        // Bot 角标计数与告警只统计 Bot 级任务，不受项目定时任务影响
        #expect(mirror.enabledScheduleCount(for: a) == 1)
        #expect(mirror.scheduleAlertLevel(for: a) == nil)
        #expect(mirror.scheduleAlertSummary(for: a) == nil)
    }

    @Test("项目定时会话无消息不显示，有 post 后进入项目会话列表并计入未读")
    func projectScheduleThreadVisibilityAndUnread() {
        let mirror = EngineMirror()
        let lead = makeBot("lead", isLead: true)
        let role = makeBot("role", projectId: "prj-1")
        mirror.apply(.bots([lead, role]))
        mirror.apply(.projects([Project(id: "prj-1", name: "项目一", leadBotId: "lead", createdAt: baseDate)]))

        let userThread = BotThread(
            id: "t-user", botId: "role", projectId: "prj-1", title: "普通会话",
            kind: .user, status: .open, lastActiveAt: baseDate.addingTimeInterval(1)
        )
        let scheduleThread = BotThread(
            id: "t-schedule", botId: "role", projectId: "prj-1", title: "定时日报",
            kind: .schedule, status: .open, lastActiveAt: baseDate.addingTimeInterval(2)
        )
        let privateScheduleThread = BotThread(
            id: "t-private-schedule", botId: "role", title: "私聊定时",
            kind: .schedule, status: .open, lastActiveAt: baseDate.addingTimeInterval(3)
        )
        mirror.apply(.threads(ThreadDelta(
            upserted: [userThread, scheduleThread, privateScheduleThread],
            removedIds: []
        )))
        #expect(!scheduleThread.isSystemBackground)
        #expect(privateScheduleThread.isSystemBackground)

        func replyTask(_ id: String, thread: String, at seconds: TimeInterval, text: String) -> DispatchTask {
            var task = DispatchTask(
                id: id, botId: role.id, botName: role.name, prompt: "",
                threadId: thread, createdAt: baseDate.addingTimeInterval(seconds)
            )
            task.status = .completed
            task.reply = TaskReply(text: text, createdAt: baseDate.addingTimeInterval(seconds + 0.1))
            return task
        }

        mirror.apply(.readCursors([
            "t-user": baseDate.addingTimeInterval(10),
            "t-schedule": baseDate
        ]))
        mirror.apply(.tasks([
            replyTask("r-user", thread: "t-user", at: 1, text: "普通回复")
        ]))

        // 无 post 轮次：项目定时会话存在于镜像，但不进入项目会话列表
        #expect(mirror.thread(id: "t-schedule") != nil)
        #expect(mirror.projectThreads(projectId: "prj-1").map(\.id).contains("t-schedule"))
        #expect(mirror.projectHomeRows(projectId: "prj-1").map(\.id) == ["t-user"])
        #expect(mirror.unreadCount(for: "t-schedule") == 0)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 0)

        // 有 post 后：显示为普通项目会话行、计入未读，私聊定时会话仍不进入项目
        mirror.apply(.tasksChanged(TaskDelta(upserted: [
            replyTask("r-schedule", thread: "t-schedule", at: 2, text: "定时汇报")
        ], removedIds: [])))
        let rows = mirror.projectHomeRows(projectId: "prj-1")
        #expect(rows.map(\.id) == ["t-schedule", "t-user"])
        let scheduleRow = rows[0]
        #expect(scheduleRow.prefixText == nil)
        #expect(scheduleRow.previewText == "定时汇报")
        #expect(scheduleRow.detailText == "定时汇报")
        #expect(scheduleRow.unreadCount == 1)
        #expect(mirror.unreadCount(for: "t-schedule") == 1)
        #expect(mirror.projectUnreadCount(projectId: "prj-1") == 1)
        #expect(!rows.contains { $0.id == "t-private-schedule" })
    }
}
