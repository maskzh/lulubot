import Foundation

/// 把任务投递给 Bot：准备工作区（MCP 注入、指令）→ 确保 Agent 在 herdr 终端中运行 → 发送消息。
/// App 与 lulubot-mcp 共用
public struct BotDispatcher: Sendable {
    public let store: BotStore
    public let runtime: HerdrCoreRuntime
    public let helpers: LuluBotHelpers

    public init(store: BotStore, runtime: HerdrCoreRuntime = HerdrCoreRuntime(), helpers: LuluBotHelpers = .locate()) {
        self.store = store
        self.runtime = runtime
        self.helpers = helpers
    }

    public enum DispatchError: LocalizedError {
        case unknownAgent(String)
        case agentNotInstalled(String)

        public var errorDescription: String? {
            switch self {
            case .unknownAgent(let id): return "未找到外部 Agent「\(id)」"
            case .agentNotInstalled(let name): return "本机未安装 \(name)"
            }
        }
    }

    public func prepareWorkspace(for bot: Bot) throws {
        guard let agent = store.agent(for: bot) else { throw DispatchError.unknownAgent(bot.agentId) }
        try WorkspaceProvisioner.prepareWorkspace(
            for: bot,
            agent: agent,
            helpers: helpers,
            sharedMCPs: store.loadSharedMCPs(),
            sharedSkillsDir: store.sharedSkillsDirURL,
            memory: MemoryBootHook.Location(database: store.memoryDatabaseURL, home: store.memoryHomeURL),
            instructionsTemplate: BotInstructions.template(sharedDir: store.sharedDirURL)
        )
    }

    /// 投递任务并记录本轮基线 turn；标记 Bot 已有对话（之后重启时恢复会话）
    public func deliver(task: DispatchTask, to bot: Bot) async throws {
        try await send(WorkspaceProvisioner.formatDispatchMessage(for: task), forTask: task.id, to: bot)
    }

    /// 投递插话：沿用原任务 task_id，并把基线 turn 推进到这条补充送达时
    public func deliverFollowUp(_ followUp: TaskFollowUp, of task: DispatchTask, to bot: Bot) async throws {
        try await send(WorkspaceProvisioner.formatFollowUpMessage(followUp, of: task), forTask: task.id, to: bot)
    }

    /// 本轮结束却没有回复：提醒 Agent 用 reply 回复（每个任务只提醒一次）
    public func remindReply(for task: DispatchTask, to bot: Bot) async throws {
        try store.updateTask(id: task.id) {
            $0.replyReminded = true
            $0.awaitTurnAfter = nil
        }
        try await send(WorkspaceProvisioner.formatReplyReminder(for: task), forTask: task.id, to: bot)
    }

    private func send(_ message: String, forTask taskId: String, to bot: Bot) async throws {
        guard let agent = store.agent(for: bot) else { throw DispatchError.unknownAgent(bot.agentId) }
        guard agent.isInstalled else { throw DispatchError.agentNotInstalled(agent.name) }
        try prepareWorkspace(for: bot)
        try await runtime.ensureSession(
            for: bot,
            command: LoginShell.wrap(agent.launchCommand(for: bot, helpers: helpers)),
            trustPrompt: agent.startupTrustPrompt,
            buildId: helpers.buildId
        )
        if bot.hasConversation, await runtime.queryStatus(for: bot).state == .offline {
            // 恢复失败（如会话记录已不存在，Agent 立即退出）：改为全新启动
            var fresh = bot
            fresh.hasConversation = false
            try await runtime.ensureSession(
                for: fresh,
                command: LoginShell.wrap(agent.launchCommand(for: fresh, helpers: helpers)),
                trustPrompt: agent.startupTrustPrompt,
                buildId: helpers.buildId
            )
        }
        let sentTurn = try await runtime.dispatch(to: bot, message: message)
        let baseline: Int
        if let sentTurn {
            baseline = sentTurn
        } else {
            baseline = await runtime.queryStatus(for: bot).turn ?? 0
        }
        try store.updateTask(id: taskId) { $0.awaitTurnAfter = baseline }
        if !bot.hasConversation, var latest = store.loadBots().first(where: { $0.id == bot.id }) {
            latest.hasConversation = true
            try store.upsertBot(latest)
        }
    }

    /// 创建 Bot：生成不重名的工作目录与会话名，写入角色设定
    public func createBot(name: String, summary: String?, agentId: String, instructions: String?) throws -> Bot {
        guard let agent = store.loadAgents().first(where: { $0.id == agentId }) else {
            throw DispatchError.unknownAgent(agentId)
        }
        let existing = store.loadBots()
        let baseSlug = name.luluBotSlug(fallback: "bot")
        var slug = baseSlug
        var suffix = 2
        while existing.contains(where: { $0.herdrSessionName == "bot-\(slug)" })
            || FileManager.default.fileExists(atPath: store.botsDataDirURL.appendingPathComponent(slug).path) {
            slug = "\(baseSlug)-\(suffix)"
            suffix += 1
        }
        let bot = Bot(
            name: name,
            agentId: agent.id,
            workspacePath: store.botsDataDirURL.appendingPathComponent(slug, isDirectory: true).path,
            herdrSessionName: "bot-\(slug)",
            memoryNamespace: "bot-\(slug)",
            summary: summary
        )
        try store.upsertBot(bot)
        try prepareWorkspace(for: bot)
        if let instructions, !instructions.isEmpty {
            try WorkspaceProvisioner.writeCustomInstructions(instructions, for: bot, agent: agent)
        }
        return bot
    }
}
