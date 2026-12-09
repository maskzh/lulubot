import Foundation
import Testing
@testable import LuluBotCore
import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("BotEngine 用量上报与生命周期")
struct BotUsageEngineTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    private func makeEngine() throws -> (BotEngine, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let engine = BotEngine(store: store, dispatcher: dispatcher)
        engine.reloadFromStore()
        return (engine, root)
    }

    @Test("handleStatusLine：主会话合并更新、无变化不重复广播、非主会话与非 Claude Code 忽略")
    func handleStatusLineFilteringAndMerging() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }

        let claudeAgent = try #require(engine.agents.first { $0.integration == .claudeCode })
        let codexAgent = try #require(engine.agents.first { $0.integration == .codex })
        let claudeBot = try engine.dispatcher.createBot(name: "ClaudeBot", summary: nil, agentId: claudeAgent.id, instructions: nil)
        let codexBot = try engine.dispatcher.createBot(name: "CodexBot", summary: nil, agentId: codexAgent.id, instructions: nil)
        engine.reloadFromStore()

        var usageEmitCount = 0
        engine.onEvent = { event in
            if case .botUsages = event { usageEmitCount += 1 }
        }

        // 主会话首次上报（含三项）
        let firstPayload = Data("""
        {
          "context_window": { "used_percentage": 35 },
          "rate_limits": {
            "five_hour": { "used_percentage": 12 },
            "seven_day": { "used_percentage": 48 }
          }
        }
        """.utf8)
        engine.handleStatusLine(botId: claudeBot.id, sessionKey: claudeBot.herdrSessionName, payload: firstPayload)
        #expect(engine.botUsages[claudeBot.id]?.contextUsedPercent == 35)
        #expect(engine.botUsages[claudeBot.id]?.fiveHourUsedPercent == 12)
        #expect(engine.botUsages[claudeBot.id]?.sevenDayUsedPercent == 48)
        #expect(usageEmitCount == 1)

        // 相同百分比重复上报不触发多余 emit
        engine.handleStatusLine(botId: claudeBot.id, sessionKey: claudeBot.herdrSessionName, payload: firstPayload)
        #expect(usageEmitCount == 1)

        // 部分字段更新：仅更新 context，保留 5h / 7d
        let partialPayload = Data(#"{"context_window":{"used_percentage":64}}"#.utf8)
        engine.handleStatusLine(botId: claudeBot.id, sessionKey: nil, payload: partialPayload)
        #expect(engine.botUsages[claudeBot.id]?.contextUsedPercent == 64)
        #expect(engine.botUsages[claudeBot.id]?.fiveHourUsedPercent == 12)
        #expect(engine.botUsages[claudeBot.id]?.sevenDayUsedPercent == 48)
        #expect(usageEmitCount == 2)

        // 非主会话（如 -sched 或群聊）忽略
        let nonMainPayload = Data(#"{"context_window":{"used_percentage":99}}"#.utf8)
        engine.handleStatusLine(botId: claudeBot.id, sessionKey: "\(claudeBot.herdrSessionName)-sched", payload: nonMainPayload)
        #expect(engine.botUsages[claudeBot.id]?.contextUsedPercent == 64)
        #expect(usageEmitCount == 2)

        // 非 Claude Code Agent 忽略
        engine.handleStatusLine(botId: codexBot.id, sessionKey: codexBot.herdrSessionName, payload: firstPayload)
        #expect(engine.botUsages[codexBot.id] == nil)
        #expect(usageEmitCount == 2)
    }

    @Test("开启新话题清 context 保留 5h/7d，全空时移除；切换 Agent 整条清空")
    func resetContextAndSwitchAgentUsageLifecycle() throws {
        let (engine, root) = try makeEngine()
        defer { try? FileManager.default.removeItem(at: root) }

        let claudeAgent = try #require(engine.agents.first { $0.integration == .claudeCode })
        let codexAgent = try #require(engine.agents.first { $0.integration == .codex })
        let bot = try engine.dispatcher.createBot(name: "ClaudeBot", summary: nil, agentId: claudeAgent.id, instructions: nil)
        engine.reloadFromStore()

        let fullPayload = Data("""
        {
          "context_window": { "used_percentage": 50 },
          "rate_limits": {
            "five_hour": { "used_percentage": 20 },
            "seven_day": { "used_percentage": 70 }
          }
        }
        """.utf8)
        engine.handleStatusLine(botId: bot.id, sessionKey: bot.herdrSessionName, payload: fullPayload)
        #expect(engine.botUsages[bot.id]?.contextUsedPercent == 50)

        // 开启新话题：仅清除 contextUsedPercent，保留 5h / 7d
        engine.resetBotContext(bot)
        #expect(engine.botUsages[bot.id]?.contextUsedPercent == nil)
        #expect(engine.botUsages[bot.id]?.fiveHourUsedPercent == 20)
        #expect(engine.botUsages[bot.id]?.sevenDayUsedPercent == 70)

        // 切换 Agent：整条移除
        engine.switchBotAgent(bot, to: codexAgent)
        #expect(engine.botUsages[bot.id] == nil)

        // 仅含 contextUsedPercent 时开启新话题：三项全空，整条移除
        let bot2 = try engine.dispatcher.createBot(name: "ClaudeBot2", summary: nil, agentId: claudeAgent.id, instructions: nil)
        engine.reloadFromStore()
        engine.handleStatusLine(botId: bot2.id, sessionKey: bot2.herdrSessionName, payload: Data(#"{"context_window":{"used_percentage":30}}"#.utf8))
        #expect(engine.botUsages[bot2.id]?.contextUsedPercent == 30)
        engine.resetBotContext(bot2)
        #expect(engine.botUsages[bot2.id] == nil)
    }
}
