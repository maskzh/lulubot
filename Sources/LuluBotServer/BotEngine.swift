import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotIM

/// 鹿鹿的业务引擎：`~/.lulubot` 的唯一编排者，负责 herdr 事件跟随、任务生命周期、群聊、定时任务、IM 与卡片。
/// 状态变化一律通过 `onEvent` 推给客户端，客户端只读镜像、通过方法发起操作。
/// - 任务投递与结束判定见 `BotEngine+Dispatch.swift`
/// - herdr 状态同步见 `BotEngine+Runtime.swift`
@MainActor
public final class BotEngine {
    /// 新 Bot 的默认名字（重名时追加序号）
    private static var newBotBaseName: String { L("新 Bot", "New Bot") }

    public let store: BotStore
    public let dispatcher: BotDispatcher
    public var runtime: HerdrCoreRuntime { dispatcher.runtime }
    let activityBridge: BotActivityBridge
    /// IM 渠道统一管理器（按 Bot 启停飞书等 IM 长连接）
    let imManager = IMChannelManager()

    /// 状态变化与一次性动作的出口（客户端镜像状态、展示通知与提示）
    public var onEvent: ((EngineEvent) -> Void)?

    public internal(set) var bots: [Bot] = [] { didSet { emit(.bots(bots)) } }
    public internal(set) var agents: [ExternalAgent] = [] { didSet { emit(.agents(agents)) } }
    /// 本机已安装的 Agent id（手机新建 Bot 时据此列出可选 Agent）
    public internal(set) var installedAgentIds: [String] = [] { didSet { emit(.installedAgents(installedAgentIds)) } }
    public internal(set) var groups: [BotGroup] = [] { didSet { emit(.groups(groups)) } }
    /// 侧栏会话（Bot 与群聊混排）保存的顺序
    public internal(set) var railOrder: [String] = [] { didSet { emit(.railOrder(railOrder)) } }
    /// 变化时只推窗口内（每个会话最近若干条）改动的任务，表达不了增量时才推整个窗口
    public internal(set) var tasks: [DispatchTask] = [] {
        didSet {
            guard !isMergingSteps else { return }
            let window = tasks.recentPerConversation()
            if let delta = TaskDelta.between(oldValue.recentPerConversation(), window) {
                if !delta.isEmpty { emit(.tasksChanged(delta)) }
            } else {
                emit(.tasks(window))
            }
        }
    }
    /// Bot 通过 render_card 创建的 A2UI 交互卡片列表
    public internal(set) var surfaces: [BotSurface] = [] { didSet { emit(.surfaces(surfaces)) } }
    /// 所有 Bot 的原生托管定时任务列表
    public internal(set) var schedules: [BotSchedule] = [] { didSet { emit(.schedules(schedules)) } }
    /// herdr 上报的各 Bot 会话状态
    public internal(set) var botStatuses: [String: BotRuntimeStatus] = [:] { didSet { emit(.botStatuses(botStatuses)) } }
    public internal(set) var sessionTitles: [String: String] = [:] { didSet { emit(.sessionTitles(sessionTitles)) } }
    /// 钩子上报的各 Bot 实时过程活动
    public internal(set) var botActivities: [String: BotActivity] = [:] { didSet { emit(.botActivities(botActivities)) } }
    /// 各 Bot 当前运行中的子 Agent 终端列表（key 为 Bot.id）
    public internal(set) var subagentsByBot: [String: [SubagentTerminalInfo]] = [:] { didSet { emit(.subagents(subagentsByBot)) } }
    /// 各 Bot 定时任务独立后台会话的运行态快照
    public internal(set) var scheduleSessionStatuses: [String: BotRuntimeStatus] = [:] {
        didSet { emit(.scheduleSessionStatuses(scheduleSessionStatuses)) }
    }
    /// 各 Bot IM 渠道的实时连接状态
    public internal(set) var imStatuses: [IMChannelKey: IMConnectionState] = [:] { didSet { emit(.imStatuses(imStatuses)) } }
    public internal(set) var featureSettings = FeatureSettings() { didSet { emit(.featureSettings(featureSettings)) } }
    public internal(set) var sharedSkills: [String] = [] { didSet { emit(.sharedSkills(sharedSkills)) } }

    /// 合并过程步骤时只发 `taskSteps`，不整表推送
    private var isMergingSteps = false
    /// 各任务「空闲确认期」结束后的复查（herdr 不会在确认期结束时再推事件）
    var turnSettleChecks: [String: Task<Void, Never>] = [:]
    var eventsProcess: Process?
    /// 已停止：事件跟随进程退出后不再重连
    var isStopped = false
    var hasInitializedSurfaces = false
    var knownBlockingSurfaceIds: Set<String> = []
    var hasLoadedInitialRuntimeStates = false
    /// Bot 与编码子 Agent 的阻塞提醒判定（代为处理中、Agent 自己在等待时不提醒）
    var blockedAlerts = BlockedAlertTracker()
    var hasLoadedInitialSubagents = false
    var refreshingSubagents = false
    var needsSubagentRefresh = false
    /// 已同步到 IM 渠道的卡片最后更新时间（surfaceId → updatedAt），用于 PATCH 去重
    var syncedIMSurfaceUpdatedAt: [String: Date] = [:]
    /// 正在执行首次 IM 卡片发送的 surfaceId 集合，防止并发重复发送
    var sendingIMSurfaceIds: Set<String> = []
    /// 后台定时任务检查循环
    var scheduleLoopTask: Task<Void, Never>?
    /// 正在投递中的定时任务 ID 集合（防止重入重复触发）
    var firingScheduleIds: Set<String> = []
    /// 各 Bot 当前会话已下发定时任务的签名缓存（按 botId + sessionMode 隔离）
    var schedulePromptTracker = SchedulePromptTracker()
    /// 定时任务投递失败提醒去重与状态追踪
    var scheduleAlertTracker = ScheduleAlertTracker()

    public init(store: BotStore = BotStore(), dispatcher: BotDispatcher? = nil) {
        self.store = store
        self.dispatcher = dispatcher ?? BotDispatcher(store: store)
        self.activityBridge = BotActivityBridge(store: store)
        // Bot 工具（reply / post / 卡片 / 定时任务 / 子 Agent）在后台写入数据后同步刷新
        store.onChange = { [weak self] in
            Task { @MainActor in self?.storeDidChange() }
        }
    }

    public var snapshot: EngineSnapshot {
        EngineSnapshot(
            bots: bots, agents: agents, groups: groups, railOrder: railOrder, tasks: tasks.recentPerConversation(),
            surfaces: surfaces, schedules: schedules, botStatuses: botStatuses, sessionTitles: sessionTitles,
            botActivities: botActivities, subagentsByBot: subagentsByBot,
            scheduleSessionStatuses: scheduleSessionStatuses, imStatuses: imStatuses,
            featureSettings: featureSettings, sharedSkills: sharedSkills, installedAgentIds: installedAgentIds
        )
    }

    /// 启动：补齐数据与工作区，再开始跟随 herdr 事件、IM 渠道与定时任务（启动即全量恢复）
    public func start() {
        try? store.bootstrap()
        reloadFromStore()
        // 已有 Bot 但缺 Lead 时补选
        if (try? store.ensureLead()) == true, let lead = store.loadBots().first(where: \.isLead) {
            try? dispatcher.prepareWorkspace(for: lead)
        }
        reloadFromStore()
        // 幂等补齐所有 Bot 的工作区配置（如统一的实时过程钩子；鹿鹿安装位置变化时同步更新路径）
        for bot in bots {
            try? dispatcher.prepareWorkspace(for: bot)
        }
        botActivities = activityBridge.loadAll()
        knownBlockingSurfaceIds = Set(surfaces.filter { $0.mode == .blocking && $0.status == .active }.map(\.id))
        hasInitializedSurfaces = true
        runtime.ensureServerCurrent()
        startFollowingEvents()
        startIMChannels()
        startScheduleLoop()
    }

    /// server 退出前停下自己拉起的后台工作：定时任务循环与 herdr 事件跟随进程（不动 herdr-core 里的 Bot）
    public func stop() {
        isStopped = true
        scheduleLoopTask?.cancel()
        eventsProcess?.terminate()
    }

    /// 彻底退出：停掉 IM、定时任务与 herdr-core
    public func shutdown() {
        stop()
        let manager = imManager
        Task { await manager.stopAll() }
        runtime.stopServer()
    }

    func emit(_ event: EngineEvent) {
        onEvent?(event)
    }

    func notify(_ kind: BotNotificationKind, bot: Bot, conversationId: String? = nil) {
        emit(.notify(kind, botId: bot.id, conversationId: conversationId))
    }

    func toast(_ message: String) {
        emit(.toast(message))
    }

    // MARK: - 持久化同步

    /// Bot 工具改动数据后（如 Agent 回复、Bot 间投递）：刷新数据并重新判定进行中任务
    public func storeDidChange() {
        reloadFromStore()
        completeRepliedTasks()
        Task { await refreshBotStates() }
    }

    /// 钩子上报了 Bot 的实时过程活动（botId 为空时全量重载）
    public func activityDidChange(botId: String?) {
        guard let botId, !botId.isEmpty else {
            botActivities = activityBridge.loadAll()
            return
        }
        let latest = activityBridge.load(botId: botId)
        guard botActivities[botId] != latest else { return }
        botActivities[botId] = latest
        recordProcessStep(botId: botId)
    }

    /// 轻量刷新任务列表（热路径：投递/完成/取消时免扫描 skills/agents/features 磁盘）
    func reloadTasksFromStore() {
        let nextTasks = store.loadTasks()
        if tasks != nextTasks { tasks = nextTasks }
    }

    func reloadFromStore() {
        let nextBots = store.loadBots()
        if bots != nextBots {
            bots = nextBots
            schedulePromptTracker.sync(bots: nextBots)
            syncIMChannels()
        }
        let nextAgents = store.loadAgents()
        if agents != nextAgents {
            agents = nextAgents
            // PATH 里找不到的命令可能是 shell alias / 函数：后台先探测好，读取「是否已安装」时不用等 shell
            let shellNames = nextAgents.filter { $0.executablePath == nil }.map(\.executableName)
            Task.detached(priority: .utility) { [weak self] in
                if !shellNames.isEmpty { LoginShell.refresh(shellNames) }
                let installed = nextAgents.filter(\.isInstalled).map(\.id)
                await MainActor.run {
                    guard let self, self.installedAgentIds != installed else { return }
                    self.installedAgentIds = installed
                }
            }
        }
        reloadTasksFromStore()
        reloadGroupsFromStore()
        reloadSurfacesFromStore()
        reloadSchedulesFromStore()
        let nextSkills = store.listSharedSkills()
        if sharedSkills != nextSkills { sharedSkills = nextSkills }
        let nextSettings = store.loadFeatureSettings()
        if featureSettings != nextSettings { featureSettings = nextSettings }
        L10n.preferredLanguage = featureSettings.language
    }

    /// 合并后台追加步骤后的任务：只更新对应任务的 steps，免全量解码
    func applyStepsUpdate(_ updated: DispatchTask) {
        isMergingSteps = true
        let merged = tasks.mergeSteps(from: updated)
        isMergingSteps = false
        if merged { emit(.taskSteps(updated)) }
    }

    public func updateFeatureSettings(_ settings: FeatureSettings) {
        L10n.preferredLanguage = settings.language
        featureSettings = settings
        try? store.saveFeatureSettings(settings)
    }

    // MARK: - Bot 与外部 Agent 生命周期

    public func updateBot(_ bot: Bot) {
        try? store.upsertBot(bot)
        try? dispatcher.prepareWorkspace(for: bot)
        reloadFromStore()
    }

    public func deleteBot(_ bot: Bot) {
        guard !bot.isLead else { return }
        runtime.stop(bot: bot)
        stopGroupSessions(of: bot) { _ in true }
        stopScheduleSession(of: bot)
        botStatuses.removeValue(forKey: bot.id)
        sessionTitles.removeValue(forKey: bot.id)
        botActivities.removeValue(forKey: bot.id)
        activityBridge.clear(botId: bot.id)
        subagentsByBot.removeValue(forKey: bot.id)
        schedulePromptTracker.clear(botId: bot.id)
        try? store.deleteBot(id: bot.id)
        reloadFromStore()
    }

    /// 重置 Bot 的外部 Agent 会话上下文：结束当前 herdr 终端并轮换会话 ID，保留聊天记录并插入分割线
    public func resetBotContext(_ bot: Bot) {
        resetSessionAndPrepare(for: bot, switchingTo: nil)
    }

    /// 切换 Bot 绑定的外部 Agent：停掉原终端、写入新 Agent 的工作区配置并开启新话题（保留聊天记录、长期记忆与工作目录）
    public func switchBotAgent(_ bot: Bot, to agent: ExternalAgent) {
        guard bot.agentId != agent.id else { return }
        resetSessionAndPrepare(for: bot, switchingTo: agent)
    }

    private func resetSessionAndPrepare(for bot: Bot, switchingTo newAgent: ExternalAgent?) {
        for pending in tasks where pending.botId == bot.id && pending.status.isPending {
            _ = try? store.updateTask(id: pending.id) {
                $0.status = .cancelled
                $0.completedAt = Date()
            }
        }

        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        if let newAgent {
            updated.agentId = newAgent.id
        }
        updated.sessionId = UUID().uuidString.lowercased()
        updated.hasConversation = false
        try? store.upsertBot(updated)
        // 新话题只针对单聊主会话；换 Agent 后群会话与定时任务独立后台会话也一并停掉并作废
        try? store.removeAgentSessions { $0 == updated.herdrSessionName }
        if newAgent != nil {
            stopGroupSessions(of: updated) { _ in true }
            stopScheduleSession(of: updated)
            try? dispatcher.prepareWorkspace(for: updated)
        }
        try? store.upsertTask(DispatchTask.contextResetMarker(for: updated))

        botStatuses[bot.id] = .offline
        sessionTitles.removeValue(forKey: bot.id)
        botActivities.removeValue(forKey: bot.id)
        activityBridge.clear(botId: bot.id)
        subagentsByBot.removeValue(forKey: bot.id)
        // 重置主会话只清 main 缓存（不影响独立后台定时会话）；切换 Agent 清全部模式缓存
        schedulePromptTracker.clear(botId: bot.id, sessionMode: newAgent == nil ? .main : nil)
        emit(.clearNotifications(botId: bot.id))
        reloadFromStore()
        if let newAgent {
            toast(L(
                "已将「\(updated.name)」切换为 \(newAgent.name) 并开启新话题",
                "Switched \"\(updated.name)\" to \(newAgent.name) with a new topic"
            ))
        } else {
            toast(L("已为「\(updated.name)」开启新话题", "Started a new topic with \"\(updated.name)\""))
        }

        let runtime = runtime
        Task.detached { [weak self] in
            runtime.stop(bot: updated)
            await self?.refreshBotStates(terminalName: updated.herdrSessionName)
        }
    }

    /// 首次启动引导：用选中的 Agent 创建 Lead「鹿鹿 / Lulu」
    public func createLead(agent: ExternalAgent) throws -> Bot {
        var lead = try dispatcher.createBot(
            name: Bot.defaultLeadName,
            summary: L("你的主助手，也负责创建和管理其他 Bot", "Your primary assistant, also manages other Bots"),
            agentId: agent.id,
            instructions: nil,
            // 内置鹿鹿保留易认的目录名
            directoryName: "lulu"
        )
        lead.isLead = true
        lead.avatar = Bot.luluAvatar
        try store.upsertBot(lead)
        try store.setLead(botId: lead.id)
        try? dispatcher.prepareWorkspace(for: lead)
        reloadFromStore()
        return lead
    }

    /// 把 lead 转交给指定 Bot（重写两边的指令与工具）
    public func makeLead(_ bot: Bot) {
        try? store.setLead(botId: bot.id)
        reloadFromStore()
        for updated in bots { try? dispatcher.prepareWorkspace(for: updated) }
    }

    /// 用选中的 Agent 直接创建 Bot；名字、头像、角色之后在对话中由 Bot 自己设置
    public func createBot(agent: ExternalAgent) throws -> Bot {
        let names = Set(bots.map(\.name))
        let name = ([Self.newBotBaseName] + (2...99).map { "\(Self.newBotBaseName) \($0)" }).first { !names.contains($0) }
            ?? "\(Self.newBotBaseName) \(bots.count + 1)"
        let bot = try dispatcher.createBot(name: name, summary: nil, agentId: agent.id, instructions: nil)
        reloadFromStore()
        return bot
    }

    public func updateAgent(_ agent: ExternalAgent) {
        var all = agents
        if let index = all.firstIndex(where: { $0.id == agent.id }) {
            all[index] = agent
        } else {
            all.append(agent)
        }
        try? store.saveAgents(all)
        reloadFromStore()
    }

    public func removeAgent(_ agent: ExternalAgent) {
        guard !agent.isBuiltin, !bots.contains(where: { $0.agentId == agent.id }) else { return }
        try? store.saveAgents(agents.filter { $0.id != agent.id })
        reloadFromStore()
    }
}
