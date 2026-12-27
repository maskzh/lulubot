import Foundation
import Testing
@testable import LuluBotClient
import LuluBotCore
import LuluBotKit

@MainActor
@Suite("系统能力 open_in_rex 目标会话解析")
struct OpenInRexTargetTests {
    private let baseDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeBot(_ id: String = "bot-1") -> Bot {
        Bot(id: id, name: "Lulu", agentId: "codex", workspacePath: "/tmp/\(id)", createdAt: baseDate)
    }

    private func makeThread(
        _ id: String,
        botId: String,
        projectId: String? = nil,
        kind: ThreadKind = .user,
        terminalName: String? = nil
    ) -> BotThread {
        BotThread(
            id: id,
            botId: botId,
            projectId: projectId,
            title: id,
            kind: kind,
            lastActiveAt: baseDate,
            run: terminalName.map { ThreadRun(terminalName: $0) }
        )
    }

    @Test("按 thread_id 命中已启动的项目会话；缺失或未启动终端一律返回 sessionNotStarted")
    func resolvesProjectThreadAndRejectsMissingTerminal() {
        let bot = makeBot()
        let mirror = EngineMirror()
        let running = makeThread("thread-running", botId: bot.id, projectId: "prj-1", terminalName: "th-running")
        let cold = makeThread("thread-cold", botId: bot.id, projectId: "prj-1", terminalName: nil)
        let emptyTerminal = makeThread("thread-empty", botId: bot.id, projectId: "prj-1", terminalName: "")
        mirror.apply(.threads(ThreadDelta(upserted: [running, cold, emptyTerminal], removedIds: [])))

        #expect(mirror.openInRexTarget(for: bot, threadId: running.id) == .terminal(threadId: running.id, terminalName: "th-running"))
        // 跨 Bot 的 thread_id 不认可
        let otherBot = makeBot("bot-2")
        let foreign = makeThread("thread-foreign", botId: otherBot.id, projectId: "prj-1", terminalName: "th-foreign")
        mirror.apply(.threads(ThreadDelta(upserted: [foreign], removedIds: [])))
        #expect(mirror.openInRexTarget(for: bot, threadId: foreign.id) == .sessionNotStarted)
        #expect(mirror.openInRexTarget(for: otherBot, threadId: foreign.id) == .terminal(threadId: foreign.id, terminalName: "th-foreign"))
        #expect(mirror.openInRexTarget(for: bot, threadId: cold.id) == .sessionNotStarted)
        #expect(mirror.openInRexTarget(for: bot, threadId: emptyTerminal.id) == .sessionNotStarted)
        #expect(mirror.openInRexTarget(for: bot, threadId: "thread-not-exist") == .sessionNotStarted)
        // 空白的 thread_id 按未传处理，回退默认会话
        #expect(mirror.openInRexTarget(for: bot, threadId: "  ") == .terminal(threadId: running.id, terminalName: "th-running"))
    }

    @Test("未传 thread_id 时回退 Bot 默认主会话；主会话未启动同样返回失败")
    func fallsBackToDefaultMainSession() {
        let bot = makeBot()
        let mirror = EngineMirror()
        let unstarted = makeThread(bot.id, botId: bot.id, kind: .default, terminalName: nil)
        mirror.apply(.threads(ThreadDelta(upserted: [unstarted], removedIds: [])))
        #expect(mirror.openInRexTarget(for: bot, threadId: nil) == .sessionNotStarted)

        let started = makeThread(bot.id, botId: bot.id, kind: .default, terminalName: "th-main")
        mirror.apply(.threads(ThreadDelta(upserted: [started], removedIds: [])))
        #expect(mirror.openInRexTarget(for: bot, threadId: nil) == .terminal(threadId: bot.id, terminalName: "th-main"))
    }
}
