import Foundation
@testable import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Testing

@MainActor
@Suite("列表行展示数据派生")
struct ListRowDataTests {
    private func makePool() -> ServerConnectionPool<ConversationModels> {
        let pool = ServerConnectionPool<ConversationModels>(
            clientKind: .mobile,
            cache: nil,
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        pool.sync(addresses: ["127.0.0.1:1"])
        return pool
    }

    @Test("对话行数据与镜像派生一致：预览、活跃时间、置顶、未读、徽标、Agent、模型与定时任务")
    func conversationRowData() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connection = try #require(pool.connections.first)
        let mirror = connection.session.mirror
        var bot = Bot(id: "bot-a", name: "助手", agentId: "codex", workspacePath: "/tmp/a")
        bot.summary = "简介"
        let thread = BotThread(id: "bot-a", botId: "bot-a", title: "助手", kind: .default)
        mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        var task = DispatchTask(id: "t1", botId: "bot-a", botName: "助手", prompt: "问题", threadId: "bot-a", createdAt: base, status: .completed)
        task.reply = TaskReply(text: "最新回复", createdAt: base.addingTimeInterval(5))
        mirror.apply(.tasks([task]))
        mirror.apply(.schedules([
            BotSchedule(id: "sch-1", botId: "bot-a", name: "日报", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true),
            BotSchedule(id: "sch-2", botId: "bot-a", name: "周报", kind: .cron(expression: "0 9 * * 1"), prompt: "汇报", enabled: false),
        ]))

        let item = ServerConversationItem(
            ref: ConversationRef(serverId: connection.id, conversationId: "bot-a"),
            connection: connection,
            target: ChatTarget(bot: bot, thread: thread)
        )
        let data = item.listItem
        #expect(data.bot == bot)
        #expect(data.subtitle == "最新回复")
        #expect(data.lastActivity == base.addingTimeInterval(5))
        #expect(data.isPinned == bot.isPinned)
        #expect(data.unreadCount == mirror.unreadCount(forBot: bot))
        #expect(data.badgeState == mirror.listBadgeState(for: bot))
        #expect(data.agent?.id == "codex")
        #expect(data.modelSummary == mirror.modelSummary(for: bot))
        #expect(data.enabledScheduleCount == 1)
        #expect(data.scheduleAlertLevel == mirror.scheduleAlertLevel(for: bot))
    }

    @Test("项目行数据带概览、标题行、成员与定时任务摘要及开放话题最新活跃时间")
    func projectRowData() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let connection = try #require(pool.connections.first)
        let mirror = connection.session.mirror
        let lead = Bot(id: "lead", name: "负责人", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
        let project = Project(id: "prj-1", name: "项目一", leadBotId: "lead", status: .active)
        let earlyThread = BotThread(
            id: "t-early", botId: "lead", projectId: "prj-1", title: "早", kind: .user,
            lastActiveAt: Date(timeIntervalSince1970: 100)
        )
        let lateThread = BotThread(
            id: "t-late", botId: "lead", projectId: "prj-1", title: "晚", kind: .user,
            lastActiveAt: Date(timeIntervalSince1970: 300)
        )
        var task = DispatchTask(
            id: "t1", botId: "lead", botName: "负责人", prompt: "问题", threadId: "t-late",
            createdAt: Date(timeIntervalSince1970: 300), status: .completed
        )
        task.reply = TaskReply(text: "晚回复", createdAt: Date(timeIntervalSince1970: 305))
        mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [earlyThread, lateThread], removedIds: [])))
        mirror.apply(.tasks([task]))
        mirror.apply(.schedules([
            BotSchedule(id: "ps-1", botId: "lead", projectId: "prj-1", name: "日报", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true, lastStatus: .failed(message: "失败")),
            BotSchedule(id: "ps-2", botId: "lead", projectId: "prj-1", name: "周报", kind: .cron(expression: "0 9 * * 1"), prompt: "汇报", enabled: false),
            BotSchedule(id: "bs-1", botId: "lead", name: "Bot 级", kind: .cron(expression: "0 9 * * *"), prompt: "汇报", enabled: true, lastStatus: .triggered),
        ]))

        let overview = try #require(mirror.projectOverview(projectId: project.id))
        let item = ServerProjectItem(connection: connection, project: project, overview: overview)
        let data = item.listItem
        #expect(data.project == project)
        #expect(data.overview == overview)
        #expect(data.latestActivity == Date(timeIntervalSince1970: 300))
        #expect(data.headline?.thread.id == "t-late")
        #expect(data.cleanSubtitle == "负责人\(L("：", ": "))晚回复")
        #expect(data.memberBots.map(\.id) == ["lead"])
        #expect(data.enabledScheduleCount == 1)
        #expect(data.hasFailedSchedule)
        #expect(data.unreadCount == overview.unreadCount)
        #expect(data.isBusy == overview.isBusy)
        #expect(data.hasWaitingConfirmation == overview.hasWaitingConfirmation)
    }

    @Test("跨服活跃项目按最近活跃倒序，无活跃时间沉底按创建时间倒序")
    func activeProjectItemsByRecentActivityOrder() throws {
        let pool = makePool()
        defer { pool.stopAll() }
        let first = try #require(pool.connections.first)
        let second = try #require(pool.add(address: "127.0.0.1:2"))

        func configure(
            _ connection: ServerConnection<ConversationModels>,
            projects: [(id: String, createdAt: TimeInterval)],
            threads: [(id: String, projectId: String, seconds: TimeInterval)]
        ) {
            let mirror = connection.session.mirror
            let lead = Bot(id: "lead-\(connection.id)", name: "负责人", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
            mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
            mirror.apply(.bots([lead]))
            mirror.apply(.projects(projects.map { entry in
                Project(
                    id: entry.id, name: entry.id, leadBotId: lead.id,
                    createdAt: Date(timeIntervalSince1970: entry.createdAt)
                )
            }))
            mirror.apply(.threads(ThreadDelta(
                upserted: threads.map { entry in
                    BotThread(
                        id: entry.id, botId: lead.id, projectId: entry.projectId, title: entry.id,
                        kind: .user, lastActiveAt: Date(timeIntervalSince1970: entry.seconds)
                    )
                },
                removedIds: []
            )))
        }
        configure(first, projects: [("p1", 10), ("p3", 30)], threads: [("t1", "p1", 100)])
        configure(second, projects: [("p2", 20), ("p4", 40)], threads: [("t2", "p2", 300)])

        // 原有顺序保持不变（连接顺序 + 单连接内创建时间升序）
        #expect(pool.activeProjectItems().map(\.project.id) == ["p1", "p3", "p2", "p4"])
        // 最近活跃倒序；无活跃时间的按创建时间倒序沉底
        #expect(
            pool.activeProjectItemsByRecentActivity().map { "\($0.connection.id)/\($0.project.id)" }
                == [
                    "\(second.id)/p2",
                    "\(first.id)/p1",
                    "\(second.id)/p4",
                    "\(first.id)/p3",
                ]
        )
    }
}
