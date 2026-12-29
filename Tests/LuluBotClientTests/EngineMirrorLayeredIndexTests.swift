import Foundation
import Observation
import Testing
@testable import LuluBotClient
@testable import LuluBotDesign
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("引擎镜像分层观察与写入时派生索引")
struct EngineMirrorLayeredIndexTests {
    private func makeBot(_ id: String) -> Bot {
        Bot(id: id, name: id, agentId: "codex", workspacePath: "/tmp/\(id)")
    }

    private func makeThread(_ id: String, bot: String, kind: ThreadKind = .user) -> BotThread {
        BotThread(id: id, botId: bot, title: id, kind: kind)
    }

    private func makeTask(
        _ id: String,
        bot: String,
        thread: String? = nil,
        status: DispatchTaskStatus = .completed,
        at seconds: TimeInterval,
        reply: String? = nil
    ) -> DispatchTask {
        var task = DispatchTask(
            id: id,
            botId: bot,
            botName: bot,
            prompt: "问题 \(id)",
            threadId: thread ?? bot,
            createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        if let reply {
            task.reply = TaskReply(text: reply, createdAt: Date(timeIntervalSince1970: seconds + 1))
        }
        return task
    }

    @Test("taskSteps 只走旁路存储，不触发已订阅的摘要、私聊话题、任务与列表行失效")
    func taskStepsDoesNotInvalidateObservedState() {
        let mirror = EngineMirror()
        let bot = makeBot("a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [makeThread("a", bot: "a", kind: .default)], removedIds: [])))
        let original = makeTask("t1", bot: "a", status: .running, at: 10)
        mirror.apply(.tasks([original]))

        final class FlagBox: @unchecked Sendable {
            var triggered = false
        }
        let summaries = FlagBox()
        let threads = FlagBox()
        let allTasks = FlagBox()
        let taskIndex = FlagBox()
        let tasks = FlagBox()
        let listItem = FlagBox()
        withObservationTracking {
            _ = mirror.conversationSummaries
        } onChange: {
            summaries.triggered = true
        }
        withObservationTracking {
            _ = mirror.threads(for: "a")
        } onChange: {
            threads.triggered = true
        }
        withObservationTracking {
            _ = mirror.tasks
        } onChange: {
            allTasks.triggered = true
        }
        withObservationTracking {
            _ = mirror.tasksByConversation
        } onChange: {
            taskIndex.triggered = true
        }
        withObservationTracking {
            _ = mirror.tasks(for: "a")
        } onChange: {
            tasks.triggered = true
        }
        withObservationTracking {
            _ = mirror.conversationListItem(for: bot)
        } onChange: {
            listItem.triggered = true
        }

        let steps = [TaskStep(text: "读取 App.swift", createdAt: Date(timeIntervalSince1970: 11))]
        var stepped = original
        stepped.steps = steps
        #expect(mirror.apply(.taskSteps(stepped)))
        #expect(!summaries.triggered)
        #expect(!threads.triggered)
        #expect(!allTasks.triggered)
        #expect(!taskIndex.triggered)
        #expect(!tasks.triggered)
        #expect(!listItem.triggered)
        #expect(mirror.tasks(for: "a").first?.steps == steps)
    }

    @Test("增量 tasksChanged 只重算受影响会话摘要，其余会话摘要保持不变")
    func tasksChangedUpdatesOnlyAffectedSummary() {
        let mirror = EngineMirror()
        let botA = makeBot("a")
        let botB = makeBot("b")
        mirror.apply(.bots([botA, botB]))
        let taskA1 = makeTask("t-a1", bot: "a", at: 1, reply: "旧回复 A")
        let taskB1 = makeTask("t-b1", bot: "b", at: 2, reply: "回复 B")
        mirror.apply(.tasks([taskB1, taskA1]))

        let previousB = mirror.conversationSummaries["b"]
        #expect(mirror.conversationSummaries["a"]?.previewText == "旧回复 A")
        #expect(previousB?.previewText == "回复 B")

        let taskA2 = makeTask("t-a2", bot: "a", at: 10, reply: "新回复 A")
        let delta = TaskDelta(upserted: [taskA2], removedIds: [])
        #expect(mirror.apply(.tasksChanged(delta)))
        #expect(mirror.conversationSummaries["a"]?.previewText == "新回复 A")
        #expect(mirror.conversationSummaries["a"]?.lastActivityAt == Date(timeIntervalSince1970: 11))
        #expect(mirror.conversationSummaries["b"] == previousB)
        #expect(mirror.lastActivity(forBot: botB) == previousB?.lastActivityAt)
    }

    @Test("sortConversations 先取键再排序：isPinned 与 lastActivity 严格各调用 items.count 次")
    func sortConversationsPrefetchesKeysOnce() {
        struct Item {
            let id: String
            let pinned: Bool
            let date: Date?
        }
        let items: [Item] = [
            Item(id: "a", pinned: false, date: Date(timeIntervalSince1970: 1)),
            Item(id: "b", pinned: true, date: Date(timeIntervalSince1970: 2)),
            Item(id: "c", pinned: false, date: Date(timeIntervalSince1970: 3)),
            Item(id: "d", pinned: true, date: nil),
            Item(id: "e", pinned: false, date: nil)
        ]
        var pinnedCalls = 0
        var activityCalls = 0
        let sorted = EngineMirror.sortConversations(
            items,
            isPinned: { item in
                pinnedCalls += 1
                return item.pinned
            },
            lastActivity: { item in
                activityCalls += 1
                return item.date
            }
        )
        #expect(pinnedCalls == items.count)
        #expect(activityCalls == items.count)
        #expect(sorted.map(\.id) == ["b", "d", "c", "a", "e"])
    }

    @Test("listBadgeState 与非工作态列表行不因 activityDisplayTick 递增失效")
    func listBadgeStateIgnoresActivityDisplayTick() {
        let mirror = EngineMirror()
        let botA = makeBot("a")
        let botB = makeBot("b")
        mirror.apply(.bots([botA, botB]))
        let threadA = makeThread("a", bot: "a", kind: .default)
        let threadB = makeThread("b", bot: "b", kind: .default)
        mirror.apply(.threads(ThreadDelta(upserted: [threadA, threadB], removedIds: [])))
        mirror.apply(.threadStatuses([
            "a": BotRuntimeStatus(state: .working),
            "b": BotRuntimeStatus(state: .idle)
        ]))

        let recent = Date()
        mirror.apply(.threadActivities([
            "a": BotActivity(
                botId: "a",
                kind: .thinking,
                previousKind: .readingFile,
                previousDetail: "App.swift",
                updatedAt: recent
            )
        ]))

        final class FlagBox: @unchecked Sendable {
            var triggered = false
        }
        let badge = FlagBox()
        let idleRow = FlagBox()
        withObservationTracking {
            _ = mirror.listBadgeState(for: botA)
        } onChange: {
            badge.triggered = true
        }
        withObservationTracking {
            _ = mirror.conversationListItem(for: botB)
        } onChange: {
            idleRow.triggered = true
        }

        mirror.activityDisplayTick &+= 1
        #expect(!badge.triggered)
        #expect(!idleRow.triggered)
    }

    @Test("taskSteps 写入旁路后，对话模型、过程详情与 snapshot 都能拿到最新步骤")
    func taskStepsReachModelsAndSnapshot() throws {
        let mirror = EngineMirror()
        let bot = makeBot("a")
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [makeThread("a", bot: "a", kind: .default)], removedIds: [])))
        let original = makeTask("t1", bot: "a", at: 10, reply: "回复内容")
        mirror.apply(.tasks([original]))

        let models = ConversationModels(
            mirror: mirror,
            remoteFiles: RemoteFiles(),
            chatFontSize: .mobile,
            showsReplyActions: false
        )
        _ = models.model(for: "a")
        let steps = [
            TaskStep(text: "读取 App.swift", createdAt: Date(timeIntervalSince1970: 10.5)),
            TaskStep(text: "运行测试", createdAt: Date(timeIntervalSince1970: 10.8))
        ]
        var stepped = original
        stepped.steps = steps
        let event = EngineEvent.taskSteps(stepped)
        #expect(mirror.apply(event))
        models.apply(event)

        #expect(mirror.tasks(for: "a").first?.steps == steps)
        #expect(mirror.snapshot().tasks.first?.steps == steps)
        let source = try #require(models.model(for: "a").replyMenuSources["r-t1"])
        #expect(source.process?.steps == steps)
    }

    @Test("仅有内部子代理唤醒任务时，摘要 previewText 为 nil，列表副标题回退 Bot 简介")
    func subagentWakeOnlyFallsBackToBotSummary() {
        let mirror = EngineMirror()
        var bot = makeBot("a")
        bot.summary = "个人助理简介"
        mirror.apply(.bots([bot]))
        mirror.apply(.threads(ThreadDelta(upserted: [makeThread("a", bot: "a", kind: .default)], removedIds: [])))
        let wake = DispatchTask(
            id: "t-wake",
            botId: "a",
            botName: "Bot a",
            prompt: "子代理唤醒",
            senderBotId: "a",
            threadId: "a",
            createdAt: Date(timeIntervalSince1970: 10),
            status: .completed
        )
        #expect(wake.isSubagentWake)
        mirror.apply(.tasks([wake]))
        #expect(mirror.conversationSummaries["a"]?.previewText == nil)
        #expect(ConversationPreview.subtitle(for: bot, mirror: mirror) == "个人助理简介")
    }
}
