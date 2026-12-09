import Foundation
import LuluBotCore

// MARK: - lulubot-mcp 与钩子：识别调用方、上报实时过程

extension BotEngine {
    /// 查询外部 Agent 用量的超时时间（秒）
    private static let usageQueryTimeout: TimeInterval = 10

    /// 识别调用方 Bot：优先按 botId（MCP 配置里的 LULUBOT_BOT_ID），否则按工作目录匹配 Bot 工作区
    /// （agy 的插件是全局的，只能靠启动它的 Agent 所在目录识别）
    public func resolveCaller(botId: String?, cwds: [String]) -> Bot? {
        if let botId, let bot = bots.first(where: { $0.id == botId }) { return bot }
        for cwd in cwds {
            if let bot = Self.bot(matchingCwd: cwd, in: bots) { return bot }
        }
        return nil
    }

    static func bot(matchingCwd cwd: String, in bots: [Bot]) -> Bot? {
        let normalized = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath().path
        return bots.first { bot in
            let workspace = URL(fileURLWithPath: bot.workspacePath).standardizedFileURL.resolvingSymlinksInPath().path
            return normalized == workspace || normalized.hasPrefix(workspace + "/")
        }
    }

    /// Agent 生命周期钩子：记下该终端里 Agent 自己的会话 id（之后按 id 恢复），更新主会话模型名，并推进 Bot 的实时过程活动。
    /// 没带会话键的视为单聊终端；群会话、定时任务后台会话（`-sched`）与子代理不展示过程，也不能覆盖主会话的活动或模型
    public func handleHook(botId: String, sessionKey: String?, payload: Data) {
        let mainSessionName = bots.first { $0.id == botId }?.herdrSessionName
        let trimmedKey = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let key = explicitKey ?? mainSessionName ?? ""
        if !key.isEmpty, let conversationId = AgentHookHandler.conversationId(inputData: payload) {
            try? store.recordAgentSession(terminal: key, conversationId: conversationId)
        }
        let isNonMainSession = !key.isEmpty && mainSessionName.map { $0 != key } == true
        guard !botId.isEmpty, !isNonMainSession else { return }
        if mainSessionName != nil,
           let model = AgentHookHandler.modelName(inputData: payload),
           botModels[botId] != model {
            botModels[botId] = model
        }
        let outcome = AgentHookHandler.process(inputData: payload, botId: botId, previous: activityBridge.load(botId: botId))
        if outcome.shouldClear {
            activityBridge.clear(botId: botId)
        } else if let activity = outcome.activity {
            activityBridge.write(activity)
        }
        activityDidChange(botId: botId)
    }

    /// Claude Code statusLine 用量上报：仅主会话且绑定 `.claudeCode` 时解析并合并更新
    public func handleStatusLine(botId: String, sessionKey: String?, payload: Data) {
        guard !botId.isEmpty, let bot = bots.first(where: { $0.id == botId }) else { return }
        let trimmedKey = sessionKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        let key = explicitKey ?? bot.herdrSessionName
        let isNonMainSession = !key.isEmpty && bot.herdrSessionName != key
        guard !isNonMainSession else { return }
        guard agents.first(where: { $0.id == bot.agentId })?.integration == .claudeCode else { return }
        guard let parsed = BotUsage.parseClaudeStatusLine(data: payload) else { return }
        let existing = botUsages[botId]
        let merged = existing?.merging(parsed) ?? parsed
        guard !merged.hasSamePercentages(as: existing) else { return }
        botUsages[botId] = merged
    }

    /// 主动刷新指定 Bot 的外部 Agent 用量：仅 `.agy` 执行 `<cmd> usage --json`，其余直接返回
    public func refreshBotUsage(botId: String) async {
        guard let bot = bots.first(where: { $0.id == botId }),
              let agent = agents.first(where: { $0.id == bot.agentId }),
              agent.integration == .agy else {
            return
        }
        let executable = agent.executableName
        guard !executable.isEmpty else { return }
        let modelName = botModels[botId]
        let timeout = Self.usageQueryTimeout
        let output = await Task.detached(priority: .utility) {
            try? LoginShell.run([executable, "usage", "--json"], timeout: timeout)
        }.value
        guard let output,
              let data = output.data(using: .utf8),
              let parsed = BotUsage.parseAgyUsage(data: data, modelName: modelName) else {
            return
        }
        guard let currentBot = bots.first(where: { $0.id == botId }),
              agents.first(where: { $0.id == currentBot.agentId })?.integration == .agy else {
            return
        }
        let existing = botUsages[botId]
        let merged = existing?.merging(parsed) ?? parsed
        guard !merged.hasSamePercentages(as: existing) else { return }
        botUsages[botId] = merged
    }
}
