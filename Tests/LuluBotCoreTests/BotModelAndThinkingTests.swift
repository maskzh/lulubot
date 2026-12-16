import Foundation
import LuluBotCore
import Testing

@Suite("Bot 模型与思考等级配置")
struct BotModelAndThinkingTests {
    @Test("4 家 Agent 各自支持的思考等级与 CLI 规范一致")
    func supportedThinkingLevelsPerIntegration() {
        #expect(AgentIntegration.claudeCode.supportedThinkingLevels == [.low, .medium, .high, .xhigh, .max])
        #expect(AgentIntegration.codex.supportedThinkingLevels == [.none, .minimal, .low, .medium, .high, .xhigh, .max])
        #expect(AgentIntegration.agy.supportedThinkingLevels == [.none, .low, .medium, .high, .xhigh, .max])
        #expect(AgentIntegration.pi.supportedThinkingLevels == [.off, .minimal, .low, .medium, .high, .xhigh, .max])
    }

    @Test("Bot 模型与思考等级字段序列化与旧 JSON 兼容解码")
    func botCodableRoundTripAndLegacyCompat() throws {
        let bot = Bot(
            id: "bot-1",
            name: "Lumi",
            agentId: "agy",
            workspacePath: "/tmp/lumi",
            model: "gemini-4-neon-high",
            thinkingLevel: "xhigh"
        )
        let data = try JSONEncoder().encode(bot)
        let decoded = try JSONDecoder().decode(Bot.self, from: data)
        #expect(decoded.model == "gemini-4-neon-high")
        #expect(decoded.thinkingLevel == "xhigh")

        // 旧版持久化数据无 model / thinkingLevel 字段时应容错解码为 nil
        var dict = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict.removeValue(forKey: "model")
        dict.removeValue(forKey: "thinkingLevel")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacyBot = try JSONDecoder().decode(Bot.self, from: legacyData)
        #expect(legacyBot.model == nil)
        #expect(legacyBot.thinkingLevel == nil)
    }
}
