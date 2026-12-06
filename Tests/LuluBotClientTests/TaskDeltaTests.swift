import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("任务增量推送")
struct TaskDeltaTests {
    private func task(_ id: String, bot: String = "a", status: DispatchTaskStatus = .completed, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, groupId: nil,
            inboxDirPath: "/tmp/\(id)", createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        return task
    }

    @Test("新任务插在最前、改动原位替换、删除按 id 移除：增量只带变化的任务，合并后与整份一致")
    func deltaCarriesOnlyChanges() throws {
        let old = [task("t2", at: 2), task("t1", at: 1), task("t0", at: 0)]
        let changed = task("t1", status: .running, at: 1)
        let new = [task("t3", at: 3), task("t2", at: 2), changed]
        let delta = try #require(TaskDelta.between(old, new))
        #expect(delta.upserted.map(\.id) == ["t3", "t1"])
        #expect(delta.removedIds == ["t0"])
        #expect(delta.applied(to: old) == new)
    }

    @Test("没有变化时增量为空；顺序被打乱时表达不了，返回 nil 由调用方推整份")
    func deltaFallsBackWhenReordered() throws {
        let old = [task("t2", at: 2), task("t1", at: 1)]
        #expect(try #require(TaskDelta.between(old, old)).isEmpty)
        #expect(TaskDelta.between(old, [task("t1", at: 1), task("t2", at: 2)]) == nil)
    }

    @Test("镜像合并增量后，按会话索引同步更新")
    func mirrorAppliesDelta() {
        let mirror = EngineMirror()
        mirror.apply(.tasks([task("t1", at: 1)]))
        let delta = TaskDelta(upserted: [task("t2", at: 2), task("b1", bot: "b", at: 2)], removedIds: [])
        #expect(mirror.apply(.tasksChanged(delta)))
        #expect(mirror.tasks(for: "a").map(\.id) == ["t1", "t2"])
        #expect(mirror.tasks(for: "b").map(\.id) == ["b1"])
    }
}

@MainActor
@Suite("推送窗口：每个会话只发最近若干条")
struct RecentTasksWindowTests {
    private func task(_ id: String, bot: String, at seconds: TimeInterval) -> DispatchTask {
        DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, groupId: nil,
            inboxDirPath: "/tmp/\(id)", createdAt: Date(timeIntervalSince1970: seconds)
        )
    }

    @Test("按会话各留最近 limit 条，保持 server 原顺序（新的在前）")
    func keepsRecentPerConversation() {
        let tasks = [task("a3", bot: "a", at: 3), task("b2", bot: "b", at: 2), task("a2", bot: "a", at: 2), task("a1", bot: "a", at: 1)]
        #expect(tasks.recentPerConversation(limit: 2).map(\.id) == ["a3", "b2", "a2"])
    }

    @Test("新消息把最旧一条挤出窗口时，增量里顺带删掉它")
    func newTaskEvictsOldestFromWindow() throws {
        let old = [task("a2", bot: "a", at: 2), task("a1", bot: "a", at: 1)]
        let new = [task("a3", bot: "a", at: 3)] + old
        let delta = try #require(TaskDelta.between(old.recentPerConversation(limit: 2), new.recentPerConversation(limit: 2)))
        #expect(delta.upserted.map(\.id) == ["a3"])
        #expect(delta.removedIds == ["a1"])
    }
}
