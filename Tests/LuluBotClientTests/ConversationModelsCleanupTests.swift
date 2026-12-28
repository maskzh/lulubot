import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotDesign
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("会话模型随关闭/删除清理")
struct ConversationModelsCleanupTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String) -> Bot {
        Bot(id: id, name: id, agentId: "codex", workspacePath: "/tmp/\(id)", createdAt: baseDate)
    }

    private func makeTask(id: String, bot: Bot, threadId: String) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot.id,
            botName: bot.name,
            prompt: "问题 \(id)",
            threadId: threadId,
            createdAt: baseDate.addingTimeInterval(10)
        )
        task.status = .completed
        task.completedAt = baseDate.addingTimeInterval(11)
        task.reply = TaskReply(text: "回复 \(id)", createdAt: baseDate.addingTimeInterval(11))
        return task
    }

    @Test("会话关闭后清理对应模型，保留开放会话、主会话与草稿模型")
    func closingThreadPrunesModelAndKeepsOpenAndDraftModels() {
        let bot = makeBot("bot-a")
        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, createdAt: baseDate)
        let openThread = BotThread(
            id: "thread-open",
            botId: bot.id,
            projectId: project.id,
            title: "待关闭会话",
            lastActiveAt: baseDate
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [openThread], removedIds: [])))
        mirror.apply(.tasks([makeTask(id: "task-1", bot: bot, threadId: openThread.id)]))
        mirror.hasLoadedSnapshot = true

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        let draft = mirror.beginDraftThread(projectId: project.id, botId: bot.id)
        models.prewarm([bot.id, openThread.id, draft.id])
        #expect(models.hasModel(for: bot.id))
        #expect(models.hasModel(for: openThread.id))
        #expect(models.hasModel(for: draft.id))

        // 关闭后的会话仍留在已关闭分页缓存，但不应保留对话模型
        var closedThread = openThread
        closedThread.status = .closed
        mirror.applyClosedThreads(projectId: project.id, threads: [closedThread], nextCursor: nil, append: false)
        let closeEvent = EngineEvent.threads(ThreadDelta(upserted: [], removedIds: [openThread.id]))
        mirror.apply(closeEvent)
        models.apply(closeEvent)

        #expect(!models.hasModel(for: openThread.id))
        #expect(models.hasModel(for: bot.id))
        #expect(models.hasModel(for: draft.id))
    }

    @Test("快照刷新后清理已删除会话模型，保留新快照中的开放会话与草稿")
    func snapshotRefreshPrunesDeletedThreadModels() {
        let bot = makeBot("bot-a")
        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, createdAt: baseDate)
        let keptThread = BotThread(
            id: "thread-kept",
            botId: bot.id,
            projectId: project.id,
            title: "保留会话",
            lastActiveAt: baseDate
        )
        let removedThread = BotThread(
            id: "thread-removed",
            botId: bot.id,
            projectId: project.id,
            title: "已删除会话",
            lastActiveAt: baseDate.addingTimeInterval(-10)
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [keptThread, removedThread], removedIds: [])))
        mirror.hasLoadedSnapshot = true

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        let draft = mirror.beginDraftThread(projectId: project.id, botId: bot.id)
        models.prewarm([bot.id, keptThread.id, removedThread.id, draft.id])
        #expect(models.hasModel(for: removedThread.id))

        let snapshotEvent = EngineEvent.threadsSnapshot([keptThread])
        mirror.apply(snapshotEvent)
        models.apply(snapshotEvent)

        #expect(!models.hasModel(for: removedThread.id))
        #expect(models.hasModel(for: keptThread.id))
        #expect(models.hasModel(for: bot.id))
        #expect(models.hasModel(for: draft.id))
    }

    @Test("Bot 删除后清理其主会话与下属会话模型，不影响其他 Bot 与草稿")
    func botsEventPrunesDeletedBotModels() {
        let botA = makeBot("bot-a")
        let botB = makeBot("bot-b")
        let project = Project(id: "prj-1", name: "项目", leadBotId: botA.id, createdAt: baseDate)
        let threadA = BotThread(
            id: "thread-a",
            botId: botA.id,
            projectId: project.id,
            title: "A 会话",
            lastActiveAt: baseDate
        )
        let threadB = BotThread(
            id: "thread-b",
            botId: botB.id,
            title: "B 会话",
            lastActiveAt: baseDate
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([botA, botB]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [threadA, threadB], removedIds: [])))
        mirror.hasLoadedSnapshot = true

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        let draft = mirror.beginDraftThread(projectId: project.id, botId: botA.id)
        models.prewarm([botA.id, botB.id, threadA.id, threadB.id, draft.id])

        let removeEvent = EngineEvent.threads(ThreadDelta(upserted: [], removedIds: [threadA.id]))
        let botsEvent = EngineEvent.bots([botB])
        mirror.apply(botsEvent)
        models.apply(botsEvent)
        mirror.apply(removeEvent)
        models.apply(removeEvent)

        #expect(!models.hasModel(for: botA.id))
        #expect(!models.hasModel(for: threadA.id))
        #expect(models.hasModel(for: botB.id))
        #expect(models.hasModel(for: threadB.id))
        #expect(models.hasModel(for: draft.id))
    }

    @Test("会话重开后可按镜像任务重建模型")
    func reopenedThreadRebuildsModel() {
        let bot = makeBot("bot-a")
        let project = Project(id: "prj-1", name: "项目", leadBotId: bot.id, createdAt: baseDate)
        let thread = BotThread(
            id: "thread-reopen",
            botId: bot.id,
            projectId: project.id,
            title: "可重开会话",
            lastActiveAt: baseDate
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        mirror.apply(.projects([project]))
        mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        let task = makeTask(id: "task-reopen", bot: bot, threadId: thread.id)
        mirror.apply(.tasks([task]))
        mirror.hasLoadedSnapshot = true

        let models = ConversationModels(mirror: mirror, remoteFiles: RemoteFiles(), chatFontSize: .mobile, showsReplyActions: false)
        models.prewarm([thread.id])
        #expect(models.hasModel(for: thread.id))

        let closeEvent = EngineEvent.threads(ThreadDelta(upserted: [], removedIds: [thread.id]))
        mirror.apply(closeEvent)
        models.apply(closeEvent)
        #expect(!models.hasModel(for: thread.id))

        let reopenEvent = EngineEvent.threads(ThreadDelta(upserted: [thread], removedIds: []))
        mirror.apply(reopenEvent)
        models.apply(reopenEvent)
        let tasksEvent = EngineEvent.tasksChanged(TaskDelta(upserted: [task], removedIds: []))
        mirror.apply(tasksEvent)
        models.apply(tasksEvent)
        models.prewarmProject(project.id)
        #expect(models.hasModel(for: thread.id))
    }
}
