import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("引擎状态镜像")
struct EngineMirrorTests {
    private func task(_ id: String, bot: String, group: String? = nil, status: DispatchTaskStatus = .completed, at seconds: TimeInterval) -> DispatchTask {
        var task = DispatchTask(
            id: id, botId: bot, botName: bot, prompt: id, groupId: group,
            inboxDirPath: "/tmp/\(id)", createdAt: Date(timeIntervalSince1970: seconds)
        )
        task.status = status
        return task
    }

    @Test("任务按会话索引：单聊按 Bot、群聊按群，组内旧的在前")
    func indexesTasksByConversation() {
        let mirror = EngineMirror()
        // server 推来的任务新的在前
        mirror.apply(.tasks([
            task("t3", bot: "a", at: 3),
            task("g1", bot: "a", group: "g", at: 2),
            task("t1", bot: "a", at: 1)
        ]))
        #expect(mirror.tasks(for: "a").map(\.id) == ["t1", "t3"])
        #expect(mirror.tasks(for: "g").map(\.id) == ["g1"])
    }

    @Test("只追加步骤时合并进索引；相同内容与通知类事件不算变化")
    func mergesStepsAndReportsChanges() {
        let mirror = EngineMirror()
        let original = task("t1", bot: "a", status: .running, at: 1)
        #expect(mirror.apply(.tasks([original])))
        #expect(!mirror.apply(.tasks([original])))

        var stepped = original
        stepped.steps = [TaskStep(text: "读取 App.swift")]
        #expect(mirror.apply(.taskSteps(stepped)))
        #expect(mirror.tasks(for: "a").first?.steps.map(\.text) == ["读取 App.swift"])
        #expect(!mirror.apply(.toast("已触发")))
    }

    @Test("群成员按群里顺序且跳过已删除的 Bot；正在回应的成员按开始先后排列")
    func groupMembersAndBusyMembers() {
        let mirror = EngineMirror()
        let a = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let b = Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        let group = BotGroup(id: "g", name: "群", memberIds: ["b", "gone", "a"])
        mirror.apply(.bots([a, b]))
        mirror.apply(.tasks([
            task("g3", bot: "a", group: "g", status: .running, at: 3),
            task("g2", bot: "b", group: "g", status: .running, at: 2),
            task("g1", bot: "a", group: "g", at: 1)
        ]))
        #expect(mirror.members(of: group).map(\.id) == ["b", "a"])
        #expect(mirror.busyMembers(of: group).map(\.bot.id) == ["b", "a"])
    }

    @Test("按会话取成员：单聊是 Bot 自己，群聊是群成员")
    func membersOfTarget() {
        let mirror = EngineMirror()
        let a = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        let b = Bot(id: "b", name: "B", agentId: "codex", workspacePath: "/tmp/b")
        mirror.apply(.bots([a, b]))
        #expect(mirror.members(of: ChatTarget.bot(a)).map(\.id) == ["a"])
        #expect(mirror.members(of: ChatTarget.group(BotGroup(id: "g", name: "群", memberIds: ["b", "a"]))).map(\.id) == ["b", "a"])
    }

    @Test("有进行中任务时 Bot 立即显示为工作中")
    func pendingTaskShowsWorking() {
        let mirror = EngineMirror()
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        mirror.apply(.bots([bot]))
        mirror.apply(.botStatuses(["a": BotRuntimeStatus(state: .idle)]))
        #expect(mirror.status(of: bot).state == .idle)
        mirror.apply(.tasks([task("t1", bot: "a", status: .running, at: 1)]))
        #expect(mirror.status(of: bot).state == .working)
    }
}
