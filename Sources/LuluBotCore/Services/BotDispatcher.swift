import Foundation

/// 把任务投递给 Bot：准备工作区（MCP 注入、指令）→ 确保 Agent 在 herdr 终端中运行 → 发送消息。
/// App 与 lulubot-mcp 共用
public struct BotDispatcher: Sendable {
    public let store: BotStore
    public let runtime: HerdrCoreRuntime
    /// server 起好本机 MCP 入口后写入 `mcpHTTP`，之后准备工作区与拉起会话都按 HTTP 注入
    public var helpers: LuluBotHelpers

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
            sharedWorkspacePath: store.botsSharedDirURL.path,
            instructionsTemplate: BotInstructions.template(sharedDir: store.sharedDirURL)
        )
    }

    /// 投递任务并记录本轮基线 turn；标记 Bot 已有对话（之后重启时恢复会话）
    public func deliver(task: DispatchTask, to bot: Bot) async throws {
        try await send(WorkspaceProvisioner.formatDispatchMessage(for: task, origin: origin(of: task)), forTask: task.id, to: session(of: bot, groupId: task.groupId))
    }

    /// 投递插话：沿用原任务 task_id，并把基线 turn 推进到这条补充送达时；要求立即发送时再按 Agent 补键
    public func deliverFollowUp(_ followUp: TaskFollowUp, of task: DispatchTask, to bot: Bot) async throws {
        // 立即发送只支持单聊；群会话各成员的投递节奏不同，第一版不补键
        let wantsSendNow = followUp.sendNow && task.groupId == nil
        // send 回执没有状态时用投递前查询兜底：发送后终端必然已进入 working，再查就晚了
        let preSendState = wantsSendNow ? await runtime.queryStatus(for: bot).state : nil
        let receipt = try await send(WorkspaceProvisioner.formatFollowUpMessage(followUp, of: task, origin: origin(of: task)), forTask: task.id, to: session(of: bot, groupId: task.groupId))
        guard wantsSendNow, let agent = store.agent(for: bot) else { return }
        // 投递时终端已空闲：消息会直接作为新一轮提交，补键只会把这一轮打断 / 吞掉
        let wasWorking = receipt?.status.map { $0 == BotRuntimeState.working.rawValue } ?? (preSendState == .working)
        guard wasWorking else { return }
        await runtime.sendNow(to: bot, integration: agent.integration)
    }

    /// 本轮结束却没有回复：提醒 Agent 用 reply 回复（每个任务只提醒一次）
    public func remindReply(for task: DispatchTask, to bot: Bot) async throws {
        try store.updateTask(id: task.id) {
            $0.replyReminded = true
            $0.awaitTurnAfter = nil
        }
        try await send(WorkspaceProvisioner.formatReplyReminder(for: task, origin: origin(of: task)), forTask: task.id, to: session(of: bot, groupId: task.groupId))
    }

    /// 消息里的来源属性（Bot 名与群名取当前值）
    private func origin(of task: DispatchTask) -> [(String, String?)] {
        BotMessageEnvelope.origin(
            of: task,
            botName: { id in store.loadBots().first { $0.id == id }?.name },
            groupName: { id in store.loadGroups().first { $0.id == id }?.name }
        )
    }

    /// 直接向 Bot 会话投递消息（按需拉起会话，不关联 DispatchTask，用于原生定时任务触发）
    public func deliverDirectMessage(_ message: String, to bot: Bot) async throws {
        _ = try await dispatchMessage(message, to: bot)
        try markConversationStartedIfNeeded(for: bot)
    }

    /// 独立定时任务的后台会话（已记下 Agent 会话 id 即视为有对话可恢复）
    public func scheduleSession(for schedule: BotSchedule, of bot: Bot) -> Bot {
        let name = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: schedule.id)
        return bot.scheduleSession(for: schedule, hasConversation: store.loadAgentSessions()[name] != nil)
    }

    /// 按定时任务的会话模式解析实际投递的目标会话
    public func targetSession(for schedule: BotSchedule, of bot: Bot) -> Bot {
        switch schedule.sessionMode {
        case .main: return bot
        case .isolated: return scheduleSession(for: schedule, of: bot)
        }
    }

    /// 任务所在的会话：群任务用该 Bot 在这个群里的独立会话（已记下 Agent 会话 id 即视为有对话可恢复），否则是单聊会话
    public func session(of bot: Bot, groupId: String?) -> Bot {
        guard let groupId else { return bot }
        let name = Bot.groupSessionName(base: bot.herdrSessionName, groupId: groupId)
        return bot.groupSession(groupId: groupId, hasConversation: store.loadAgentSessions()[name] != nil)
    }

    @discardableResult
    private func send(_ message: String, forTask taskId: String, to bot: Bot) async throws -> HerdrSendReceipt? {
        let receipt = try await dispatchMessage(message, to: bot)
        let baseline: Int
        if let sentTurn = receipt?.turn {
            baseline = sentTurn
        } else {
            baseline = await runtime.queryStatus(for: bot).turn ?? 0
        }
        try store.updateTask(id: taskId) {
            guard $0.status.isPending, $0.reply == nil else { return }
            $0.awaitTurnAfter = baseline
        }
        try markConversationStartedIfNeeded(for: bot)
        return receipt
    }

    /// 按需拉起会话并投递一条消息，返回送入时的回执；终端在查状态之后才真正退出时，重新拉起会话后再投递一次
    private func dispatchMessage(_ message: String, to bot: Bot) async throws -> HerdrSendReceipt? {
        do {
            return try await dispatchOnce(message, to: bot)
        } catch where HerdrCoreRuntime.isFinishedError(error) {
            // 查状态时终端还在（正在退出），送到时已结束（如 codex 优雅退出慢）：只重试一次
            return try await dispatchOnce(message, to: bot)
        }
    }

    private func dispatchOnce(_ message: String, to bot: Bot) async throws -> HerdrSendReceipt? {
        let didStart = try await ensureAgentSession(for: bot)
        if didStart {
            // 刚启动的终端必然不在 working；首条任务也不走立即发送
            let turn = try await runtime.dispatchInitialTask(
                name: bot.herdrSessionName,
                message: message,
                cwd: bot.workspacePath,
                displayName: bot.name
            )
            return HerdrSendReceipt(turn: turn, status: nil)
        }
        return try await runtime.dispatch(to: bot, message: message)
    }

    /// 确保目标 Bot 的工作区与 herdr 会话就绪（恢复失败时自动回退全新启动），返回本次是否新启动或重启了会话
    @discardableResult
    private func ensureAgentSession(for bot: Bot) async throws -> Bool {
        guard let agent = store.agent(for: bot) else { throw DispatchError.unknownAgent(bot.agentId) }
        guard agent.isInstalledRechecked else { throw DispatchError.agentNotInstalled(agent.name) }
        try prepareWorkspace(for: bot)
        let launch = Self.resolvedLaunch(bot: bot, integration: agent.integration, sessions: store.loadAgentSessions())
        let sharedWorkspacePath = store.botsSharedDirURL.path
        let didStart = try await runtime.ensureSession(
            for: bot,
            command: LoginShell.wrap(agent.launchCommand(
                for: launch.bot,
                helpers: helpers,
                conversationId: launch.conversationId,
                sharedWorkspacePath: sharedWorkspacePath
            )),
            trustPrompt: agent.startupTrustPrompt,
            buildId: helpers.buildId
        )
        if bot.hasConversation, await runtime.queryStatus(for: bot).state == .offline {
            // 恢复失败（如会话记录已不存在，Agent 立即退出）：改为全新启动
            var fresh = bot
            fresh.hasConversation = false
            return try await runtime.ensureSession(
                for: fresh,
                command: LoginShell.wrap(agent.launchCommand(
                    for: fresh,
                    helpers: helpers,
                    sharedWorkspacePath: sharedWorkspacePath
                )),
                trustPrompt: agent.startupTrustPrompt,
                buildId: helpers.buildId
            )
        }
        return didStart
    }

    /// 群会话是否有对话以记下的会话 id 为准，单聊首次投递后标记 Bot 已有对话
    private func markConversationStartedIfNeeded(for bot: Bot) throws {
        if !bot.hasConversation, var latest = store.loadBots().first(where: { $0.id == bot.id }),
           latest.herdrSessionName == bot.herdrSessionName {
            latest.hasConversation = true
            try store.upsertBot(latest)
        }
    }

    /// 启动时实际恢复的会话：记下了 Agent 会话 id 就按 id 恢复；没记下而同一工作目录里已有该 Bot 的群会话或定时后台会话时，
    /// agy / Codex 的「恢复最近一次」可能接到其他会话上，改为全新启动（Claude Code 始终按 id 恢复，不受影响）
    static func resolvedLaunch(bot: Bot, integration: AgentIntegration, sessions: [String: String]) -> (bot: Bot, conversationId: String?) {
        if let conversationId = sessions[bot.herdrSessionName] { return (bot, conversationId) }
        let groupPrefix = Bot.groupSessionName(base: bot.herdrSessionName, groupId: "")
        guard bot.hasConversation, integration != .claudeCode,
              sessions.keys.contains(where: { $0.hasPrefix(groupPrefix) || Bot.isScheduleSessionName($0, base: bot.herdrSessionName) }) else { return (bot, nil) }
        var fresh = bot
        fresh.hasConversation = false
        return (fresh, nil)
    }

    /// 创建 Bot：生成不重名的工作目录与会话名，写入角色设定
    /// 新建 Bot 目录短 ID 的位数（UUID 十六进制前缀）
    static let shortIdLength = 6

    /// 新建 Bot：工作目录、herdr 会话名、记忆命名空间默认用不含名字的短 ID（`bot-<id 前缀>`），改名后不会对不上；
    /// directoryName 指定时沿用它（内置鹿鹿为 lulu），会话名与命名空间为 `bot-<目录名>`
    public func createBot(
        name: String,
        summary: String?,
        agentId: String,
        instructions: String?,
        directoryName: String? = nil
    ) throws -> Bot {
        guard let agent = store.loadAgents().first(where: { $0.id == agentId }) else {
            throw DispatchError.unknownAgent(agentId)
        }
        let existing = store.loadBots()
        let id = UUID().uuidString.lowercased()
        let isTaken = { (dir: String, session: String) in
            existing.contains { $0.herdrSessionName == session }
                || FileManager.default.fileExists(atPath: self.store.botsDataDirURL.appendingPathComponent(dir).path)
        }
        let dir: String
        let session: String
        if let directoryName {
            var candidate = directoryName
            var suffix = 2
            while isTaken(candidate, "bot-\(candidate)") {
                candidate = "\(directoryName)-\(suffix)"
                suffix += 1
            }
            (dir, session) = (candidate, "bot-\(candidate)")
        } else {
            // 撞名时取更长的 ID 前缀（UUID 去掉连字符共 32 位）
            let hex = id.replacingOccurrences(of: "-", with: "")
            let length = (Self.shortIdLength...hex.count).first { !isTaken("bot-\(hex.prefix($0))", "bot-\(hex.prefix($0))") } ?? hex.count
            dir = "bot-\(hex.prefix(length))"
            session = dir
        }
        let bot = Bot(
            id: id,
            name: name,
            agentId: agent.id,
            workspacePath: store.botsDataDirURL.appendingPathComponent(dir, isDirectory: true).path,
            herdrSessionName: session,
            memoryNamespace: session,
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
