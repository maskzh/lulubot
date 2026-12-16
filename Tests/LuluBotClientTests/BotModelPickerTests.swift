import Foundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import LuluBotKit
import Testing

@Suite("模型目录事件与选择器选项")
struct BotModelPickerTests {
    @Test("EngineEvent.agentModels 编解码与 EngineMirror 同步")
    @MainActor
    func agentModelsEventAndMirror() throws {
        let catalog: [String: [AgentModelOption]] = [
            "agy": [
                AgentModelOption(id: "gemini-4-neon-high", label: "Gemini 4 Neon (High)"),
                AgentModelOption(id: "claude-opus-5-5-high", label: "Claude Opus 5.5 (High)")
            ]
        ]
        let event = EngineEvent.agentModels(catalog)
        let encoded = try EngineProtocol.encode(event)
        let decoded = try EngineProtocol.decode(EngineEvent.self, from: encoded)
        guard case .agentModels(let decodedCatalog) = decoded else {
            Issue.record("解码结果不是 .agentModels")
            return
        }
        #expect(decodedCatalog == catalog)

        let mirror = EngineMirror()
        #expect(mirror.apply(decoded))
        #expect(mirror.agentModels == catalog)
        #expect(!mirror.apply(decoded))
    }

    @Test("BotModelPickerOptions 默认项展示上报模型，自定义模型保留不丢失")
    func pickerOptionsBuilding() {
        let catalog = [
            AgentModelOption(id: "opus", label: "Opus"),
            AgentModelOption(id: "sonnet", label: "Sonnet")
        ]
        let items = BotModelPickerOptions.modelOptions(
            selectedModel: "custom-model",
            catalog: catalog,
            reportedModel: "sonnet"
        )
        #expect(items.first?.id == BotModelPickerOptions.defaultOptionId)
        #expect(items.first?.title.contains("sonnet") == true)
        #expect(items.map(\.id) == ["", "opus", "sonnet", "custom-model"])

        let thinking = BotModelPickerOptions.thinkingOptions(integration: .claudeCode, selectedLevel: nil)
        #expect(thinking.map(\.id) == ["", "low", "medium", "high", "xhigh", "max"])
        #expect(!AgentIntegration.agy.supportsThinkingLevel)
        #expect(AgentIntegration.agy.supportedThinkingLevels.isEmpty)
        #expect(AgentIntegration.claudeCode.supportsThinkingLevel)
        #expect(AgentIntegration.codex.supportsThinkingLevel)
        #expect(AgentIntegration.pi.supportsThinkingLevel)
    }

    @Test("EngineMirror.isBotBusy 按进行中主会话任务与运行态准确判定")
    @MainActor
    func botBusyDetection() {
        let bot = Bot(
            id: "bot-busy",
            name: "Lumi",
            agentId: "claude-code",
            workspacePath: "/tmp/lumi",
            herdrSessionName: "bot-lumi"
        )
        let mirror = EngineMirror()
        mirror.apply(.bots([bot]))
        #expect(!mirror.isBotBusy(bot))

        mirror.apply(.botStatuses([bot.id: BotRuntimeStatus(state: .working)]))
        #expect(mirror.isBotBusy(bot))

        mirror.apply(.botStatuses([bot.id: BotRuntimeStatus(state: .blocked)]))
        #expect(mirror.isBotBusy(bot))

        mirror.apply(.botStatuses([bot.id: BotRuntimeStatus(state: .idle)]))
        #expect(!mirror.isBotBusy(bot))

        let runningTask = DispatchTask(
            id: "task-1",
            botId: bot.id,
            botName: bot.name,
            prompt: "hi",
            displayPrompt: "hi",
            status: .running
        )
        mirror.apply(.tasks([runningTask]))
        #expect(mirror.isBotBusy(bot))

        var doneTask = runningTask
        doneTask.status = .completed
        mirror.apply(.tasks([doneTask]))
        #expect(!mirror.isBotBusy(bot))
    }
}
