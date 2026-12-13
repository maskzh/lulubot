import Foundation
import Testing
@testable import LuluBotCore

@Suite("任务上限、历史归档与状态清理")
struct TaskHistoryTests {
    private func makeStore() throws -> (BotStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        return (store, root)
    }

    private func makeBot(_ store: BotStore, id: String = UUID().uuidString.lowercased(), name: String) -> Bot {
        Bot(
            id: id,
            name: name,
            agentId: "claude-code",
            workspacePath: store.botsDataDirURL.appendingPathComponent("bot-\(id.prefix(6))", isDirectory: true).path
        )
    }

    private func makeTask(
        _ bot: Bot,
        index: Int,
        base: Date,
        status: DispatchTaskStatus = .completed,
        groupId: String? = nil
    ) -> DispatchTask {
        DispatchTask(
            botId: bot.id,
            botName: bot.name,
            prompt: "\(index)",
            groupId: groupId,
            createdAt: base.addingTimeInterval(TimeInterval(index)),
            completedAt: base.addingTimeInterval(TimeInterval(index)),
            status: status
        )
    }

    private func historyURL(for bot: Bot) -> URL {
        URL(fileURLWithPath: bot.workspacePath, isDirectory: true).appendingPathComponent("history.jsonl")
    }

    private func readHistoryLines(_ url: URL) throws -> [Data] {
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n").compactMap { $0.data(using: .utf8) }
    }

    @Test("每个会话独立保留 200 条终态任务，超出的写入 history.jsonl")
    func perConversationLimitAndArchive() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let botA = makeBot(store, name: "A")
        let botB = makeBot(store, name: "B")
        try store.saveBots([botA, botB])
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        for index in 0..<205 {
            try store.upsertTask(makeTask(botA, index: index, base: base))
        }
        for index in 0..<3 {
            try store.upsertTask(makeTask(botB, index: index, base: base))
        }

        let tasksA = store.loadTasks().filter { $0.botId == botA.id }
        let tasksB = store.loadTasks().filter { $0.botId == botB.id }
        #expect(tasksA.count == 200)
        #expect(tasksA.first?.prompt == "204")
        #expect(tasksB.count == 3)

        let lines = try readHistoryLines(historyURL(for: botA))
        #expect(lines.count == 5)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for line in lines {
            let record = try decoder.decode(TaskHistoryRecord.self, from: line)
            #expect(record.task.botId == botA.id)
        }
    }

    @Test("进行中任务永远保留，不占终态任务额度")
    func pendingTasksAlwaysKept() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        for index in 0..<205 {
            try store.upsertTask(makeTask(bot, index: index, base: base))
        }
        for index in 205..<210 {
            try store.upsertTask(makeTask(bot, index: index, base: base, status: .running))
        }

        let tasks = store.loadTasks().filter { $0.botId == bot.id }
        #expect(tasks.count == 205)
        #expect(tasks.filter { $0.status.isPending }.count == 5)
        #expect(tasks.filter { !$0.status.isPending }.count == 200)
    }

    @Test("加载更早：tasks.json 余量与 history 归档合并分页，不重不漏")
    func pagingMergesCurrentAndArchived() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<260 {
            try store.upsertTask(makeTask(bot, index: index, base: base))
        }

        let first = store.loadTaskHistory(conversationId: bot.id, beforeTaskId: nil, limit: 100)
        #expect(first.tasks.count == 100)
        #expect(first.tasks.first?.prompt == "160")
        #expect(first.tasks.last?.prompt == "259")
        #expect(first.hasMore)

        let second = store.loadTaskHistory(conversationId: bot.id, beforeTaskId: first.tasks.first?.id, limit: 100)
        #expect(second.tasks.count == 100)
        #expect(second.tasks.first?.prompt == "60")
        #expect(second.tasks.last?.prompt == "159")
        #expect(second.hasMore)

        let third = store.loadTaskHistory(conversationId: bot.id, beforeTaskId: second.tasks.first?.id, limit: 100)
        #expect(third.tasks.count == 60)
        #expect(third.tasks.first?.prompt == "0")
        #expect(third.tasks.last?.prompt == "59")
        #expect(!third.hasMore)

        let allIds = (first.tasks + second.tasks + third.tasks).map(\.id)
        #expect(Set(allIds).count == 260)
    }

    @Test("群任务归档到群数据目录，群成员任务与群发言共享同一份上限")
    func groupHistoryUsesGroupDirectory() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        let group = BotGroup(id: "grp-1", name: "群", memberIds: [bot.id, "other"])
        try store.saveBots([bot])
        try store.upsertGroup(group)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        for index in 0..<205 {
            try store.upsertTask(makeTask(bot, index: index, base: base, groupId: group.id))
        }

        #expect(store.loadTasks().filter { $0.groupId == group.id }.count == 200)
        let history = store.groupsDataDirURL.appendingPathComponent(group.id, isDirectory: true)
            .appendingPathComponent("history.jsonl")
        #expect(try readHistoryLines(history).count == 5)

        let page = store.loadTaskHistory(conversationId: group.id, beforeTaskId: nil, limit: 200)
        #expect(page.tasks.count == 200)
        #expect(page.hasMore)
    }

    @Test("被淘汰任务的卡片随任务写进同一行 history，并从 surfaces.json 移除")
    func archivedSurfacesMoveWithTask() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let oldest = makeTask(bot, index: 0, base: base)
        var taskWithSurface = oldest
        taskWithSurface.reply = TaskReply(text: "看卡片", surfaceIds: ["surf-old"])
        try store.upsertTask(taskWithSurface)
        let surface = BotSurface(id: "surf-old", botId: bot.id, taskId: oldest.id, components: [])
        try store.upsertSurface(surface)

        for index in 1..<205 {
            try store.upsertTask(makeTask(bot, index: index, base: base))
        }

        #expect(store.surface(id: "surf-old") == nil)
        let lines = try readHistoryLines(historyURL(for: bot))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archived = lines.compactMap { try? decoder.decode(TaskHistoryRecord.self, from: $0) }
        let record = try #require(archived.first { $0.task.id == oldest.id })
        #expect(record.surfaces?.map(\.id) == ["surf-old"])

        let page = store.loadTaskHistory(conversationId: bot.id, beforeTaskId: nil, limit: 300)
        #expect(page.surfaces.map(\.id) == ["surf-old"])
    }

    @Test("被淘汰任务把终态时的 Agent 绑定写进 history 记录")
    func archivedTaskCarriesAgentBinding() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        var oldest = makeTask(bot, index: 0, base: base)
        oldest.agentId = "agent-930849"
        oldest.agentName = "自定义 Claude"
        oldest.integration = "claudeCode"
        oldest.agentSessionId = "raw-session"
        oldest.cwd = bot.workspacePath
        try store.upsertTask(oldest)
        for index in 1..<201 {
            try store.upsertTask(makeTask(bot, index: index, base: base))
        }

        let lines = try readHistoryLines(historyURL(for: bot))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let archived = lines.compactMap { try? decoder.decode(TaskHistoryRecord.self, from: $0) }
        let record = try #require(archived.first { $0.task.id == oldest.id })
        #expect(record.agentId == "agent-930849")
        #expect(record.agentName == "自定义 Claude")
        #expect(record.integration == "claudeCode")
        #expect(record.agentSessionId == "raw-session")
        #expect(record.cwd == bot.workspacePath)
    }

    @Test("history 行兼容只有 task 的旧格式，并跳过损坏行")
    func historyReadsTaskOnlyAndSkipsBrokenLines() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let task = makeTask(bot, index: 0, base: base)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let taskOnly = try encoder.encode(["task": task])
        let url = historyURL(for: bot)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        data.append(taskOnly)
        data.append(0x0A)
        data.append(Data("{坏行".utf8))
        data.append(0x0A)
        try data.write(to: url)

        let page = store.loadTaskHistory(conversationId: bot.id, beforeTaskId: nil, limit: 50)
        #expect(page.tasks.map(\.id) == [task.id])
        #expect(page.surfaces.isEmpty)
        #expect(!page.hasMore)
    }

    @Test("删除 Bot：清理单聊任务、卡片、游标、排序、会话记录与归档，群成员任务保留")
    func deleteBotCleansState() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let botA = makeBot(store, name: "A")
        let botB = makeBot(store, name: "B")
        let group = BotGroup(id: "grp-1", name: "群", memberIds: [botA.id, botB.id])
        try store.saveBots([botA, botB])
        try store.upsertGroup(group)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let soloA = makeTask(botA, index: 0, base: base)
        let groupA = makeTask(botA, index: 1, base: base, groupId: group.id)
        let soloB = makeTask(botB, index: 2, base: base)
        for task in [soloA, groupA, soloB] { try store.upsertTask(task) }
        try store.upsertSurface(BotSurface(id: "surf-a", botId: botA.id, components: []))
        try store.upsertSurface(BotSurface(id: "surf-b", botId: botB.id, components: []))
        try store.saveReadCursors([botA.id: base, botB.id: base, group.id: base])
        try store.arrangeConversations(order: [botA.id, botB.id, group.id])
        try store.recordAgentSession(terminal: botA.herdrSessionName, conversationId: "conv-a")
        try store.recordAgentSession(terminal: Bot.scheduleSessionName(base: botA.herdrSessionName, scheduleId: "sched-poll-0001"), conversationId: "conv-a-sched")
        try store.recordAgentSession(terminal: Bot.groupSessionName(base: botA.herdrSessionName, groupId: group.id), conversationId: "conv-a-group")
        try store.recordAgentSession(terminal: botB.herdrSessionName, conversationId: "conv-b")
        try store.recordAgentSession(terminal: "sub-test", conversationId: "conv-sub")
        let archiveURL = historyURL(for: botA)
        try FileManager.default.createDirectory(at: archiveURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: archiveURL)

        try store.deleteBot(id: botA.id)

        #expect(store.loadBots().map(\.id) == [botB.id])
        let remaining = store.loadTasks()
        #expect(!remaining.contains { $0.id == soloA.id })
        #expect(remaining.contains { $0.id == groupA.id })
        #expect(remaining.contains { $0.id == soloB.id })
        #expect(store.loadSurfaces().map(\.id) == ["surf-b"])
        #expect(store.loadReadCursors()?[botA.id] == nil)
        #expect(store.loadReadCursors()?[group.id] == base)
        #expect(!store.loadRailOrder().contains(botA.id))
        let sessions = store.loadAgentSessions()
        #expect(sessions[botA.herdrSessionName] == nil)
        #expect(sessions[Bot.scheduleSessionName(base: botA.herdrSessionName, scheduleId: "sched-poll-0001")] == nil)
        #expect(sessions["sub-test"] == "conv-sub")
        #expect(sessions[botB.herdrSessionName] == "conv-b")
        #expect(!FileManager.default.fileExists(atPath: archiveURL.path))
    }

    @Test("启动修剪孤儿条目：对不上现有 Bot/群的会话、游标、排序、任务与卡片被丢弃")
    func pruneOrphanedState() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        let group = BotGroup(id: "grp-1", name: "群", memberIds: [bot.id, "other"])
        try store.saveBots([bot])
        try store.upsertGroup(group)
        let base = Date(timeIntervalSince1970: 1_700_000_000)

        let validSolo = makeTask(bot, index: 0, base: base)
        let validGroup = makeTask(bot, index: 1, base: base, groupId: group.id)
        let orphan = DispatchTask(botId: "ghost", botName: "Ghost", prompt: "旧", status: .completed)
        for task in [validSolo, validGroup, orphan] { try store.upsertTask(task) }
        try store.upsertSurface(BotSurface(id: "surf-valid", botId: bot.id, components: []))
        try store.upsertSurface(BotSurface(id: "surf-orphan", botId: "ghost", components: []))
        try store.saveReadCursors([bot.id: base, group.id: base, "ghost": base])
        try store.arrangeConversations(order: [bot.id, group.id, "ghost"])
        try store.recordAgentSession(terminal: bot.herdrSessionName, conversationId: "conv")
        try store.recordAgentSession(terminal: Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: "sched-poll-0001"), conversationId: "conv-sched")
        try store.recordAgentSession(terminal: "bot-orphan", conversationId: "conv-orphan")
        try store.recordAgentSession(terminal: "sub-test", conversationId: "conv-sub")
        let orphanArchive = store.botsDataDirURL.appendingPathComponent("bot-ghost", isDirectory: true)
            .appendingPathComponent("history.jsonl")
        try FileManager.default.createDirectory(at: orphanArchive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: orphanArchive)

        try store.pruneOrphanedState()

        #expect(store.loadTasks().map(\.id).sorted() == [validSolo.id, validGroup.id].sorted())
        #expect(store.loadSurfaces().map(\.id) == ["surf-valid"])
        #expect(store.loadReadCursors()?.keys.sorted() == [bot.id, group.id].sorted())
        #expect(!store.loadRailOrder().contains("ghost"))
        let sessions = store.loadAgentSessions()
        #expect(sessions[bot.herdrSessionName] == "conv")
        #expect(sessions[Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: "sched-poll-0001")] == "conv-sched")
        #expect(sessions["bot-orphan"] == nil)
        #expect(sessions["sub-test"] == "conv-sub")
        #expect(!FileManager.default.fileExists(atPath: orphanArchive.path))
    }

    @Test("tasks.json 与 surfaces.json 使用紧凑编码，旧 pretty 文件仍可读取")
    func compactEncodingAndLegacyReads() throws {
        let (store, root) = try makeStore()
        defer { try? FileManager.default.removeItem(at: root) }
        let bot = makeBot(store, name: "A")
        try store.saveBots([bot])
        let task = makeTask(bot, index: 0, base: Date(timeIntervalSince1970: 1_700_000_000))
        try store.upsertTask(task)
        try store.upsertSurface(BotSurface(id: "surf-1", botId: bot.id, components: []))

        let tasksText = try String(contentsOf: store.tasksFileURL, encoding: .utf8)
        let surfacesText = try String(contentsOf: store.surfacesFileURL, encoding: .utf8)
        #expect(!tasksText.contains("\n"))
        #expect(!surfacesText.contains("\n"))

        // 旧版本写出的 pretty 文件照常读取
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([task]).write(to: store.tasksFileURL)
        #expect(store.loadTasks().map(\.id) == [task.id])
    }
}
