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

    @Test("项目行数据带项目概览双行副标题与开放话题最新活跃时间")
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
        mirror.apply(.agents([ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)]))
        mirror.apply(.bots([lead]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [earlyThread, lateThread], removedIds: [])))

        let overview = try #require(mirror.projectOverview(projectId: project.id))
        let item = ServerProjectItem(connection: connection, project: project, overview: overview)
        let data = item.listItem
        #expect(data.project == project)
        #expect(data.overview == overview)
        #expect(data.latestActivity == Date(timeIntervalSince1970: 300))
        #expect(data.subtitle == ProjectSubtitle.forOverview(overview))
        #expect(data.secondarySubtitle == ProjectSubtitle.secondaryForOverview(overview))
        #expect(data.unreadCount == overview.unreadCount)
        #expect(data.isBusy == overview.isBusy)
        #expect(data.hasWaitingConfirmation == overview.hasWaitingConfirmation)
    }
}
