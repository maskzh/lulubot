import Foundation
import LuluBotCore
import Testing

@Suite("Bot 模型与思考等级（effort）配置")
struct BotModelAndThinkingTests {
    @Test("4 家 Agent 各自支持的 effort 等级与 CLI 规范一致")
    func supportedEffortsPerIntegration() {
        #expect(AgentIntegration.claudeCode.supportedEfforts == [.low, .medium, .high, .xhigh, .max])
        #expect(AgentIntegration.codex.supportedEfforts == [.none, .minimal, .low, .medium, .high, .xhigh, .max])
        #expect(AgentIntegration.agy.supportedEfforts.isEmpty)
        #expect(AgentIntegration.pi.supportedEfforts == [.off, .minimal, .low, .medium, .high, .xhigh, .max])
    }

    @Test("Bot 模型与 effort 字段序列化及旧 thinkingLevel JSON 兼容解码")
    func botCodableRoundTripAndLegacyCompat() throws {
        let bot = Bot(
            id: "bot-1",
            name: "Lumi",
            agentId: "codex",
            workspacePath: "/tmp/lumi",
            model: "gpt-6.3-astra",
            effort: "xhigh"
        )
        let data = try JSONEncoder().encode(bot)
        let decoded = try JSONDecoder().decode(Bot.self, from: data)
        #expect(decoded.model == "gpt-6.3-astra")
        #expect(decoded.effort == "xhigh")

        // 旧版持久化数据使用 thinkingLevel 字段时应兼容解码到 effort
        var legacyThinkingDict = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacyThinkingDict.removeValue(forKey: "effort")
        legacyThinkingDict["thinkingLevel"] = "high"
        let legacyThinkingData = try JSONSerialization.data(withJSONObject: legacyThinkingDict)
        let migratedBot = try JSONDecoder().decode(Bot.self, from: legacyThinkingData)
        #expect(migratedBot.effort == "high")

        // 更早期持久化数据无 model / effort 字段时应容错解码为 nil
        var dict = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict.removeValue(forKey: "model")
        dict.removeValue(forKey: "effort")
        let legacyData = try JSONSerialization.data(withJSONObject: dict)
        let legacyBot = try JSONDecoder().decode(Bot.self, from: legacyData)
        #expect(legacyBot.model == nil)
        #expect(legacyBot.effort == nil)
    }
}
