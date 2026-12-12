import Foundation
import Testing
@testable import LuluBotCore

@Suite("群会话：与单聊隔离、共用工作目录、按会话 id 恢复")
struct GroupSessionTests {
    @Test("群会话换终端名与会话 id，工作目录和 Bot id 不变；同一群派生结果固定")
    func groupSessionDerivation() {
        let bot = Bot(name: "Alice", agentId: ExternalAgent.claudeCode.id, workspacePath: "/tmp/alice")
        let session = bot.groupSession(groupId: "abcdef123456", hasConversation: true)
        #expect(session.id == bot.id)
        #expect(session.workspacePath == bot.workspacePath)
        #expect(session.herdrSessionName == "\(bot.herdrSessionName)-gabcdef")
        #expect(session.hasConversation)
        #expect(UUID(uuidString: session.effectiveSessionId) != nil)
        #expect(session.effectiveSessionId == bot.groupSession(groupId: "abcdef123456", hasConversation: false).effectiveSessionId)
        #expect(session.effectiveSessionId != bot.groupSession(groupId: "zzzzzz", hasConversation: false).effectiveSessionId)
        #expect(session.effectiveSessionId != bot.effectiveSessionId)
    }

    @Test("恢复时有记下的会话 id 就按 id 恢复，并带上会话环境变量")
    func resumeByConversationId() {
        let helpers = LuluBotHelpers(mcpPath: "/x/lulubot-mcp", memoryPath: nil)
        var bot = Bot(name: "Alice", agentId: ExternalAgent.agy.id, workspacePath: "/tmp/alice")
        bot.hasConversation = true
        let agy = ExternalAgent.agy.launchCommand(for: bot, helpers: helpers, conversationId: "conv-1")
        #expect(agy.contains("--conversation") && agy.contains("conv-1") && !agy.contains("--continue"))
        #expect(agy.contains("\(Bot.sessionKeyEnvName)=\(bot.herdrSessionName)"))
        #expect(ExternalAgent.agy.launchCommand(for: bot, helpers: helpers).contains("--continue"))

        let codex = ExternalAgent.codex.launchCommand(for: bot, helpers: helpers, conversationId: "sess-9")
        #expect(codex.contains("sess-9") && !codex.contains("--last"))

        bot.hasConversation = false
        #expect(!ExternalAgent.agy.launchCommand(for: bot, helpers: helpers, conversationId: "conv-1").contains("conv-1"))
    }

    @Test("Claude Code 在终端里 /clear 后会话 id 改变：恢复时按记下的 id，而不是 Bot 的初始会话 id")
    func claudeResumesClearedConversation() {
        let helpers = LuluBotHelpers(mcpPath: "/x/lulubot-mcp", memoryPath: nil)
        var bot = Bot(name: "Alice", agentId: ExternalAgent.claudeCode.id, workspacePath: "/tmp/alice")
        bot.hasConversation = true
        let resumed = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers, conversationId: "cleared-id")
        #expect(resumed.contains("cleared-id"))
        #expect(!resumed.contains(bot.effectiveSessionId))
        // 没记下会话 id 时仍按 Bot 的会话 id 恢复
        let fallback = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers)
        #expect(fallback.contains(bot.effectiveSessionId) && fallback.contains("--resume"))
        // 全新启动不受记录影响
        bot.hasConversation = false
        let fresh = ExternalAgent.claudeCode.launchCommand(for: bot, helpers: helpers, conversationId: "cleared-id")
        #expect(!fresh.contains("cleared-id") && fresh.contains("--session-id"))
    }

    @Test("记录、读取、按条件清除终端的 Agent 会话 id")
    func agentSessionStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lulubot-session-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        try store.recordAgentSession(terminal: "bot-a", conversationId: "1")
        try store.recordAgentSession(terminal: "bot-a-gabc", conversationId: "2")
        #expect(store.loadAgentSessions() == ["bot-a": "1", "bot-a-gabc": "2"])
        try store.removeAgentSessions { $0.hasPrefix("bot-a-g") }
        #expect(store.loadAgentSessions() == ["bot-a": "1"])
    }

    @Test("钩子载荷里取 Agent 会话 id：agy 用 conversationId，Claude / Codex 用 session_id")
    func hookConversationId() {
        #expect(AgentHookHandler.conversationId(inputData: Data(#"{"conversationId":"c1","hookEventName":"Stop"}"#.utf8)) == "c1")
        #expect(AgentHookHandler.conversationId(inputData: Data(#"{"session_id":"s1","hook_event_name":"Stop"}"#.utf8)) == "s1")
        #expect(AgentHookHandler.conversationId(inputData: Data(#"{"hookEventName":"Stop"}"#.utf8)) == nil)
    }

    @Test("单聊没记下会话 id 但同目录已有群会话时，agy / Codex 不按「最近一次」恢复，免得接到群会话上")
    func mainSessionAvoidsResumingGroupConversation() {
        var bot = Bot(name: "Alice", agentId: ExternalAgent.agy.id, workspacePath: "/tmp/alice")
        bot.hasConversation = true
        let group = Bot.groupSessionName(base: bot.herdrSessionName, groupId: "abcdef")
        let risky = BotDispatcher.resolvedLaunch(bot: bot, integration: .agy, sessions: [group: "g1"])
        #expect(!risky.bot.hasConversation && risky.conversationId == nil)

        let recorded = BotDispatcher.resolvedLaunch(bot: bot, integration: .agy, sessions: [group: "g1", bot.herdrSessionName: "m1"])
        #expect(recorded.bot.hasConversation && recorded.conversationId == "m1")

        let noGroup = BotDispatcher.resolvedLaunch(bot: bot, integration: .codex, sessions: [:])
        #expect(noGroup.bot.hasConversation && noGroup.conversationId == nil)

        let claude = BotDispatcher.resolvedLaunch(bot: bot, integration: .claudeCode, sessions: [group: "g1"])
        #expect(claude.bot.hasConversation)
    }
}

