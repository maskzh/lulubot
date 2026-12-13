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
    public internal(set) var dispatcher: BotDispatcher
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
    /// 语音识别是否可用（由 server 按 DeepSeek API Key 状态写入，客户端据此决定长按说话是否可用）
    public internal(set) var speechRecognitionAvailable = false { didSet { emit(.speechRecognitionAvailable(speechRecognitionAvailable)) } }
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
    /// Bot 通过 render 创建的 A2UI 交互卡片列表
    public internal(set) var surfaces: [BotSurface] = [] { didSet { emit(.surfaces(surfaces)) } }
    /// 所有 Bot 的原生托管定时任务列表
    public internal(set) var schedules: [BotSchedule] = [] { didSet { emit(.schedules(schedules)) } }
    /// herdr 上报的各 Bot 会话状态
    public internal(set) var botStatuses: [String: BotRuntimeStatus] = [:] { didSet { emit(.botStatuses(botStatuses)) } }
    public internal(set) var sessionTitles: [String: String] = [:] { didSet { emit(.sessionTitles(sessionTitles)) } }
    /// 钩子上报的各 Bot 主会话当前模型名
    public internal(set) var botModels: [String: String] = [:] { didSet { emit(.botModels(botModels)) } }
    /// 各 Bot 当前上下文与配额用量
    public internal(set) var botUsages: [String: BotUsage] = [:] { didSet { emit(.botUsages(botUsages)) } }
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
    /// 各会话的已读游标（conversationId → lastReadAt）
    public internal(set) var readCursors: [String: Date] = [:] { didSet { emit(.readCursors(readCursors)) } }
    /// 本机是否已安装 Rex（供移动端决定是否展示 Rex 会话入口）
    public internal(set) var isRexInstalled: Bool = false { didSet { emit(.rexInstalled(isRexInstalled)) } }
    /// 本机 Rex 安装状态探测器（默认按宿主机标准路径探测，单测可注入）
    private let rexInstalledDetector: @Sendable () -> Bool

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
    /// 各 Bot 当前正在独立后台定时会话（`-sched`）中执行的定时任务 ID
    var activeIsolatedScheduleIds: [String: String] = [:]
    /// 各 Bot 当前正在主会话中执行的定时任务 ID
    var activeMainScheduleIds: [String: String] = [:]
    /// 各定时任务投递代次（暂停或删除时递增，用于丢弃仍在后台投递中的旧结果）
    var scheduleDeliveryGenerations: [String: UInt64] = [:]
    /// 正在后台停止 `-sched` 独立定时会话的 Bot ID 集合（防止状态刷新时重复触发停止）
    var stoppingScheduleSessionBotIds: Set<String> = []
    /// 正在后台回收空闲主会话的 Bot ID 集合（防止重复回收）
    var reclaimingBotIds: Set<String> = []
    /// 上次检查空闲回收的时间
    var lastIdleReclaimCheckAt: Date?
    /// 各 Bot 当前会话已下发定时任务的签名缓存（按 botId + sessionMode 隔离）
    var schedulePromptTracker = SchedulePromptTracker()
    /// 定时任务投递失败提醒去重与状态追踪
    var scheduleAlertTracker = ScheduleAlertTracker()
    /// 各 Bot 的话题归档写入器（任务进入终态时追加 JSONL）
    var topicArchives: [String: TopicArchiveWriter] = [:]

    public init(
        store: BotStore = BotStore(),
        dispatcher: BotDispatcher? = nil,
        rexInstalledDetector: @escaping @Sendable () -> Bool = { RexLauncher.isInstalledOnHost() }
    ) {
        self.store = store
        self.dispatcher = dispatcher ?? BotDispatcher(store: store)
        self.activityBridge = BotActivityBridge(store: store)
        self.rexInstalledDetector = rexInstalledDetector
        self.isRexInstalled = rexInstalledDetector()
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
            featureSettings: featureSettings, sharedSkills: sharedSkills, installedAgentIds: installedAgentIds,
            readCursors: readCursors, isRexInstalled: isRexInstalled, botModels: botModels, botUsages: botUsages,
            homeDirectory: NSHomeDirectory(), speechRecognitionAvailable: speechRecognitionAvailable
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
        // 启动时清掉对不上现有 Bot/群的残留，并收口终态任务遗留的 active blocking 卡片
        try? store.pruneOrphanedState()
        reloadFromStore()
        normalizeStaleBlockingSurfaces()
        // 幂等补齐所有 Bot 的工作区配置（如统一的实时过程钩子；鹿鹿安装位置变化时同步更新路径）
        for bot in bots {
            try? dispatcher.prepareWorkspace(for: bot)
        }
        botActivities = activityBridge.loadAll()
        initializeReadCursorsIfNeeded()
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

    /// - conversationId：提示所属会话（Bot 或群 id），nil 为与会话无关的全局提示
    func toast(_ message: String, conversationId: String? = nil) {
        emit(.toast(message, conversationId: conversationId))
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

    /// 读取更早的会话历史：解析归档可能较慢，放到后台线程避免卡住主线程
    func taskHistory(conversationId: String, beforeTaskId: String?, limit: Int) async -> TaskHistoryPage {
        // 单次最多取 4 页，避免异常请求撑大应答
        let clampedLimit = max(1, min(limit, EngineProtocol.historyPageSize * 4))
        let store = self.store
        return await Task.detached(priority: .userInitiated) {
            store.loadTaskHistory(conversationId: conversationId, beforeTaskId: beforeTaskId, limit: clampedLimit)
        }.value
    }

    /// 启动时收口长期 active 的 blocking 卡片：所属任务已终态（或已归档且没有进行中任务）时置为已取消
    func normalizeStaleBlockingSurfaces() {
        let pendingTaskIds = Set(tasks.filter(\.status.isPending).map(\.id))
        let pendingBotIds = Set(tasks.filter(\.status.isPending).map(\.botId))
        let knownTaskIds = Set(tasks.map(\.id))
        let changed = (try? store.dismissActiveBlockingSurfaces { surface in
            if let taskId = surface.taskId {
                // 任务还在但不进行中：必然已终态，直接收口
                if knownTaskIds.contains(taskId) { return !pendingTaskIds.contains(taskId) }
                // 任务已归档或删除：只有该 Bot 还有进行中任务时才可能是它在等待
                return !pendingBotIds.contains(surface.botId)
            }
            return !pendingBotIds.contains(surface.botId)
        }) ?? false
        if changed { reloadSurfacesFromStore() }
    }

    func reloadFromStore() {
        let nextBots = store.loadBots()
        if bots != nextBots {
            bots = nextBots
            let activeBotIds = Set(nextBots.map(\.id))
            let prunedModels = botModels.filter { activeBotIds.contains($0.key) }
            if botModels != prunedModels { botModels = prunedModels }
            let prunedUsages = botUsages.filter { activeBotIds.contains($0.key) }
            if botUsages != prunedUsages { botUsages = prunedUsages }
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
        refreshRexInstalledStatus()
    }

    /// 重新探测宿主机是否安装可用 Rex；仅状态变化时触发广播
    public func refreshRexInstalledStatus() {
        let nextRexInstalled = rexInstalledDetector()
        if isRexInstalled != nextRexInstalled { isRexInstalled = nextRexInstalled }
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
        let previous = bots.first { $0.id == bot.id }
        try? store.upsertBot(bot)
        try? dispatcher.prepareWorkspace(for: bot)
        // 换了定时任务的 Agent：停掉旧的后台会话并作废会话记录，下次触发时用新 Agent 重新开
        if let previous, previous.scheduleSession(hasConversation: false).agentId != bot.scheduleSession(hasConversation: false).agentId {
            stopScheduleSession(of: bot)
        }
        reloadFromStore()
    }

    public func deleteBot(_ bot: Bot) {
        guard !bot.isLead else { return }
        runtime.stop(bot: bot)
        stopGroupSessions(of: bot) { _ in true }
        stopScheduleSession(of: bot)
        activeMainScheduleIds.removeValue(forKey: bot.id)
        botStatuses.removeValue(forKey: bot.id)
        sessionTitles.removeValue(forKey: bot.id)
        botModels.removeValue(forKey: bot.id)
        botUsages.removeValue(forKey: bot.id)
        botActivities.removeValue(forKey: bot.id)
        activityBridge.clear(botId: bot.id)
        subagentsByBot.removeValue(forKey: bot.id)
        schedulePromptTracker.clear(botId: bot.id)
        readCursors.removeValue(forKey: bot.id)
        // 移除它在所有群里的成员关系（群历史发言保留）
        for group in groups where group.memberIds.contains(bot.id) {
            _ = try? store.updateGroup(id: group.id) { latest in
                latest.memberIds.removeAll { $0 == bot.id }
                latest.seenIds.removeValue(forKey: bot.id)
            }
        }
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
            guard let cancelled = try? store.updateTask(id: pending.id, {
                $0.status = .cancelled
                $0.completedAt = Date()
                // 此时 Bot 仍是切换前的绑定，先固化再归档
                captureTerminalAgentBinding(on: &$0, bot: bot)
            }) else { continue }
            archiveTopicTaskIfNeeded(cancelled)
        }
        // 收口遗留的活跃 blocking 卡片，防止开启新话题后旧浮层仍挡住输入框
        _ = try? store.dismissActiveBlockingSurfaces { $0.botId == bot.id }

        var updated = bots.first(where: { $0.id == bot.id }) ?? bot
        if let newAgent {
            updated.agentId = newAgent.id
        }
        updated.sessionId = UUID().uuidString.lowercased()
        updated.hasConversation = false
        try? store.upsertBot(updated)
        // 新话题只针对单聊主会话；换 Agent 后群会话与定时任务独立后台会话也一并停掉并作废
        if newAgent != nil {
            stopGroupSessions(of: updated) { _ in true }
            stopScheduleSession(of: updated)
            try? dispatcher.prepareWorkspace(for: updated)
        }
        activeMainScheduleIds.removeValue(forKey: bot.id)
        try? store.upsertTask(DispatchTask.contextResetMarker(for: updated))

        botStatuses[bot.id] = .offline
        sessionTitles.removeValue(forKey: bot.id)
        botModels.removeValue(forKey: bot.id)
        if newAgent != nil {
            botUsages.removeValue(forKey: bot.id)
        } else if var usage = botUsages[bot.id] {
            usage.contextUsedPercent = nil
            if usage.isEmpty {
                botUsages.removeValue(forKey: bot.id)
            } else if botUsages[bot.id] != usage {
                botUsages[bot.id] = usage
            }
        }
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
            ), conversationId: updated.id)
        } else {
            toast(L("已为「\(updated.name)」开启新话题", "Started a new topic with \"\(updated.name)\""), conversationId: updated.id)
        }

        let runtime = runtime
        let store = store
        Task.detached { [weak self] in
            runtime.stop(bot: updated)
            // 停掉之后再忘掉会话 id：旧 Agent 退出过程中的钩子可能把旧 id 写回
            try? store.removeAgentSessions { $0 == updated.herdrSessionName }
            await self?.refreshBotStates(terminalName: updated.herdrSessionName)
        }
    }

    /// 任务进入终态后追加到当前话题文件；群聊与定时会话不归档
    func archiveTopicTaskIfNeeded(_ task: DispatchTask) {
        guard task.groupId == nil, !task.status.isPending, task.status != .contextReset,
              let bot = bots.first(where: { $0.id == task.botId }) else { return }
        let writer = topicArchives[bot.id] ?? TopicArchiveWriter(workspacePath: bot.workspacePath)
        topicArchives[bot.id] = writer
        // 话题开始时间取该任务之前最后一条上下文重置标记；没有标记时由写入器用首次写入时间命名
        let topicStart = tasks
            .filter { $0.botId == bot.id && $0.groupId == nil && $0.status == .contextReset && $0.createdAt <= task.createdAt }
            .map(\.createdAt)
            .max()
        writer.append(task, botName: bot.name, sessionId: bot.effectiveSessionId, topicStart: topicStart)
    }

    /// 把 Bot 当前的 Agent 绑定固化到任务上；任务终态后不再随 Bot 切换变化
    func captureTerminalAgentBinding(on task: inout DispatchTask, bot: Bot) {
        let agent = store.agent(for: bot)
        task.agentId = bot.agentId
        task.agentName = agent?.name
        task.integration = agent?.integration.rawValue
        // 原始会话 id 优先取钩子记下的值，没有时回落到 Bot 的有效会话 id
        task.agentSessionId = store.loadAgentSessions()[bot.herdrSessionName] ?? bot.effectiveSessionId
        task.cwd = bot.workspacePath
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
        initializeReadCursor(for: lead.id)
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
        initializeReadCursor(for: bot.id)
        return bot
    }

    // MARK: - 会话已读 / 未读游标

    /// 启动时初始化已读游标：首次无落盘文件时把全部存量 Bot / 群聊的历史默认标为已读，避免升级后满屏红点
    func initializeReadCursorsIfNeeded(now: Date = Date()) {
        let allIds = bots.map(\.id) + groups.map(\.id)
        if let stored = store.loadReadCursors() {
            var next = stored
            var changed = false
            for id in allIds where next[id] == nil {
                next[id] = initialCursorForConversation(id, now: now)
                changed = true
            }
            if readCursors != next { readCursors = next }
            if changed { try? store.saveReadCursors(next) }
            return
        }
        var initial: [String: Date] = [:]
        for id in allIds {
            initial[id] = initialCursorForConversation(id, now: now)
        }
        readCursors = initial
        try? store.saveReadCursors(initial)
    }

    /// 新建 Bot / 群聊时为其写入初始游标（空会话略早于当前秒，避免同秒内首条回复被截断吞掉）
    func initializeReadCursor(for conversationId: String, now: Date = Date()) {
        guard readCursors[conversationId] == nil else { return }
        var next = readCursors
        next[conversationId] = UnreadCalculator.emptyConversationInitialCursor(now: now)
        readCursors = next
        try? store.saveReadCursors(next)
    }

    /// 将指定会话已读游标单调前进至 `date`，并广播清除对应系统通知（一端已读 → 全端消未读 + 消横幅）
    public func markRead(conversationId: String, at date: Date) {
        if let current = readCursors[conversationId], date <= current { return }
        var next = readCursors
        next[conversationId] = date
        readCursors = next
        try? store.saveReadCursors(next)
        emit(.clearNotifications(botId: conversationId))
    }

    /// 将指定会话手动标为未读：回退游标到最新一条可计未读事件之前（尚无可计事件时不操作）
    public func markUnread(conversationId: String) {
        guard let rollback = UnreadCalculator.unreadRollbackCursor(
            for: conversationId,
            tasks: tasks,
            surfaces: surfaces
        ) else { return }
        var next = readCursors
        next[conversationId] = rollback
        readCursors = next
        try? store.saveReadCursors(next)
    }

    /// 用户在某会话主动交互（发消息、提交卡片、处理阻塞）后，自动将已读游标推进到当前最新事件
    func markConversationReadToLatest(_ conversationId: String, now: Date = Date()) {
        let latest = UnreadCalculator.latestEventDate(for: conversationId, tasks: tasks, surfaces: surfaces)
        let target: Date
        if let latest {
            target = max(latest, readCursors[conversationId] ?? latest)
        } else if readCursors[conversationId] == nil {
            target = UnreadCalculator.emptyConversationInitialCursor(now: now)
        } else {
            return
        }
        markRead(conversationId: conversationId, at: target)
    }

    private func initialCursorForConversation(_ conversationId: String, now: Date) -> Date {
        UnreadCalculator.latestEventDate(for: conversationId, tasks: tasks, surfaces: surfaces)
            ?? UnreadCalculator.emptyConversationInitialCursor(now: now)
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
        guard !agent.isBuiltin, !bots.contains(where: { $0.agentId == agent.id || $0.scheduleAgentId == agent.id }) else { return }
        try? store.saveAgents(agents.filter { $0.id != agent.id })
        reloadFromStore()
    }
}
