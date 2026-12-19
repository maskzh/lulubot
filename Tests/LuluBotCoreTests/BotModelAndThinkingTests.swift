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

    @Test("模型精简可读名解析：剥离路径前缀、方括号后缀与日期尾巴，精简代号尾巴并合并版本号")
    func modelSummaryPrettify() {
        #expect(BotModelSummary.prettify("tw/google/models/gemini-4-neon[1m]") == "4 Neon")
        #expect(BotModelSummary.prettify("deepseek/deepseek-v4-1-flash") == "4.1 Flash")
        #expect(BotModelSummary.prettify("magpie/deepseek/deepseek-flash") == "Flash")
        #expect(BotModelSummary.prettify("deepseek/deepseek-flash[1m]") == "Flash")
        #expect(BotModelSummary.prettify("tw/codex/gpt-6.3-astra") == "6.3 Astra")
        #expect(BotModelSummary.prettify("claude-sonnet-5-5-20260514") == "5.5 Sonnet")
        #expect(BotModelSummary.prettify("google-ai-ultra/gemini-4-neon:thinking") == "4 Neon")
        #expect(BotModelSummary.prettify("Claude Opus 5.5") == "5.5 Opus")
        #expect(BotModelSummary.prettify("deepseek-flash · magpie") == "Flash")
        #expect(BotModelSummary.prettify("DeepSeek V4.1 Flash") == "4.1 Flash")
        #expect(BotModelSummary.prettify("Gemini 4 Neon · Google Gemini") == "4 Neon")
        #expect(BotModelSummary.prettify("GPT-6.3 Astra · ChatGPT · Max") == "6.3 Astra")

        // 厂商识别（驱动模型标签前的厂商图标）
        #expect(ModelProvider.detect(from: "tw/google/models/gemini-4-neon[1m]") == .google)
        #expect(ModelProvider.detect(from: "magpie/deepseek/deepseek-flash") == .deepseek)
        #expect(ModelProvider.detect(from: "tw/codex/gpt-6.3-astra") == .openai)
        #expect(ModelProvider.detect(from: "claude-sonnet-5-5") == .anthropic)
        #expect(ModelProvider.detect(from: "unknown-custom-model") == .unknown)
    }

    @Test("BotModelSummary 优先级：显式模型优先、回退运行时上报、思考等级受 Agent 支持约束")
    func modelSummaryResolutionAndEffortTiers() {
        let catalog = [
            AgentModelOption(id: "tw/google/models/gemini-4-neon[1m]", label: "Gemini 4 Neon (1M)"),
        ]

        // 显式配置模型优先于运行时上报，且命中目录 label
        let explicit = BotModelSummary.resolve(
            configuredModel: "tw/google/models/gemini-4-neon[1m]",
            reportedModel: "claude-sonnet-5-5",
            catalog: catalog,
            configuredEffort: "high",
            supportsEffort: true
        )
        #expect(explicit?.displayName == "4 Neon")
        #expect(explicit?.detailLabel.hasPrefix("Gemini 4 Neon · ") == true)
        #expect(explicit?.provider == .google)
        #expect(explicit?.rawModelId == "tw/google/models/gemini-4-neon[1m]")
        #expect(explicit?.effort == .high)

        // 未配置时回退到运行时上报模型
        let fallback = BotModelSummary.resolve(
            configuredModel: nil,
            reportedModel: "claude-sonnet-5-5",
            catalog: [],
            configuredEffort: "medium",
            supportsEffort: true
        )
        #expect(fallback?.displayName == "5.5 Sonnet")
        #expect(fallback?.provider == .anthropic)
        #expect(fallback?.effort == .medium)

        // Agent 不支持 effort（如 AGY）时不输出思考等级图标
        let noEffortSupport = BotModelSummary.resolve(
            configuredModel: "gemini-4-neon",
            reportedModel: nil,
            catalog: [],
            configuredEffort: "high",
            supportsEffort: false
        )
        #expect(noEffortSupport?.effort == nil)

        // 均为空时返回 nil
        #expect(BotModelSummary.resolve(configuredModel: "  ", reportedModel: nil) == nil)

        // 思考等级仪表盘进度单调递增
        let orderedEfforts: [AgentEffort] = [.off, .minimal, .low, .medium, .high, .xhigh, .max]
        for index in 1..<orderedEfforts.count {
            #expect(orderedEfforts[index].gaugeProgress > orderedEfforts[index - 1].gaugeProgress)
        }
        #expect(AgentEffort.off.gaugeProgress == 0.0)
        #expect(AgentEffort.none.gaugeProgress == 0.0)
        #expect(AgentEffort.max.gaugeProgress == 1.0)
    }
}
