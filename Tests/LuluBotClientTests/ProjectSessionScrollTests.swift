import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotDesign
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("项目会话预编译与冷缓存回填滚动")
struct ProjectSessionScrollTests {
    private static let waitLimit: Duration = .seconds(10)
    private static let pollInterval: Duration = .milliseconds(20)

    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func waitUntil(_ condition: @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + Self.waitLimit
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    private func makeBot(_ id: String = "lead") -> Bot {
        Bot(id: id, name: id, agentId: "codex", workspacePath: "/tmp/\(id)", createdAt: baseDate)
    }

    private func completedTask(
        id: String,
        bot: Bot,
        threadId: String,
        at seconds: TimeInterval,
        text: String? = nil
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot.id,
            botName: bot.name,
            prompt: "问题 \(id)",
            threadId: threadId,
            createdAt: baseDate.addingTimeInterval(seconds)
        )
        task.status = .completed
        task.completedAt = baseDate.addingTimeInterval(seconds + 1)
        task.reply = TaskReply(
            text: text ?? "项目会话回复 \(UUID().uuidString)\n\n第二段",
            createdAt: baseDate.addingTimeInterval(seconds + 1)
        )
        return task
    }

    private func isReplyMarkdown(_ row: TranscriptDisplayRow) -> Bool {
        if case .replyMarkdown = row.kind { return true }
        return false
    }

    private func isReplyBlock(_ row: TranscriptDisplayRow) -> Bool {
        if case .replyBlock = row.kind { return true }
        return false
    }

    @Test("未拿到首份快照时 prewarmProject 不预建模型；快照就绪后纯数据预编译且历史回复不误判新到达")
    func prewarmProjectWaitsForSnapshotAndDoesNotPrebuildCards() async throws {
        let bot = makeBot()
        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, createdAt: baseDate)
        let thread = BotThread(
            id: "thread-1",
            botId: bot.id,
            projectId: project.id,
            title: "项目会话",
            lastActiveAt: baseDate
        )
        let task = completedTask(id: "task-1", bot: bot, threadId: thread.id, at: 10)
        let surface = BotSurface(
            id: "surface-\(UUID().uuidString)",
            botId: bot.id,
            threadId: thread.id,
            components: []
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        mirror.apply(.tasks([task]))
        mirror.apply(.surfaces([surface]))
        mirror.hasLoadedSnapshot = false

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        #expect(ConversationModels.projectPrewarmLimit == 5)
        models.prewarmProject(project.id)
        #expect(!models.hasModel(for: thread.id))

        mirror.hasLoadedSnapshot = true
        models.prewarmProject(project.id)
        #expect(models.hasModel(for: thread.id))
        let model = models.model(for: thread.id)
        #expect(model.arrivedReplyId == nil)
        try await waitUntil {
            model.displayRows.contains(where: isReplyMarkdown)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(model.arrivedReplyId == nil)
        // 纯数据预编译不预建 A2UI 卡片控制器
        #expect(!A2UISurfaceControllerCache.hasCachedController(for: surface.id))
    }

    @Test("prewarmProject 只预编译项目主页展示顺序最前的 5 条开放会话")
    func prewarmProjectCapsAtLimit() {
        let bot = makeBot()
        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, createdAt: baseDate)
        var threads: [BotThread] = []
        var tasks: [DispatchTask] = []
        for index in 0..<7 {
            let thread = BotThread(
                id: "thread-\(index)",
                botId: bot.id,
                projectId: project.id,
                title: "会话 \(index)",
                lastActiveAt: baseDate.addingTimeInterval(TimeInterval(index))
            )
            threads.append(thread)
            tasks.append(completedTask(id: "task-\(index)", bot: bot, threadId: thread.id, at: TimeInterval(index)))
        }
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: threads, removedIds: [])))
        mirror.apply(.tasks(tasks))
        mirror.hasLoadedSnapshot = true

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        models.prewarmProject(project.id)
        let expected = mirror.projectHomeRows(projectId: project.id).prefix(ConversationModels.projectPrewarmLimit).map(\.id)
        #expect(expected.count == ConversationModels.projectPrewarmLimit)
        #expect(expected == ["thread-6", "thread-5", "thread-4", "thread-3", "thread-2"])
        for thread in threads {
            #expect(models.hasModel(for: thread.id) == expected.contains(thread.id))
        }
    }

    @Test("冷缓存回填展示行变化时，贴底状态按策略无动画瞬时落底，翻看历史不被拉回")
    func coldBackfillRowsChangeTriggersImmediateBottom() async throws {
        let bot = makeBot()
        let task = completedTask(
            id: "cold-task",
            bot: bot,
            threadId: bot.id,
            at: 10,
            text: "冷缓存回复 \(UUID().uuidString)\n\n![截图](/tmp/\(UUID().uuidString).png)\n\n收尾段落"
        )
        let model = BotConversationModel(botId: bot.id, fileExists: { _ in true }, showsReplyActions: false)
        model.update(tasks: [task])
        let placeholderRows = model.displayRows
        #expect(!placeholderRows.contains(where: isReplyBlock))

        try await waitUntil { model.displayRows != placeholderRows }
        #expect(model.displayRows.contains(where: isReplyBlock))
        #expect(model.arrivedReplyId == nil)
        #expect(TranscriptContentScrollPolicy.shouldSnapToBottomImmediately(
            wasPinnedToBottom: true,
            rowContentChanged: model.displayRows != placeholderRows
        ))
        #expect(!TranscriptContentScrollPolicy.shouldSnapToBottomImmediately(
            wasPinnedToBottom: false,
            rowContentChanged: true
        ))
        #expect(!TranscriptContentScrollPolicy.shouldSnapToBottomImmediately(
            wasPinnedToBottom: true,
            rowContentChanged: false
        ))
    }
}
