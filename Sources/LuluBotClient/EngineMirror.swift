import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 会话列表摘要索引项：写入任务时派生，列表行直接读取避免读取时重算
public struct ConversationSummary: Equatable, Sendable {
    /// 最近一条可展示消息的纯文本预览（全为内部子代理唤醒且无正式回复时为 nil，调用方回退到默认文案）
    public let previewText: String?
    /// 最近一次动静时间（最后一条任务的回复时间，未回复时取发出时间）
    public let lastActivityAt: Date?

    public init(previewText: String?, lastActivityAt: Date?) {
        self.previewText = previewText
        self.lastActivityAt = lastActivityAt
    }
}

/// 引擎状态镜像：只由 server 推来的快照与事件写入，Mac 与 iOS 共用；平台副作用（预编译、通知等）由持有方在事件写入后处理
@MainActor
@Observable
public final class EngineMirror {
    /// 每个会话保留的最近消息条数（与 server 推送窗口一致）
    public static let visibleHistoryLimit = EngineProtocol.historyLimitPerConversation

    public private(set) var bots: [Bot] = []
    /// Bot 列表单调版本号：每次 `bots` 变更递增，供 `@` 目录缓存轻量化校验
    public private(set) var botsRevision = 0
    public private(set) var agents: [ExternalAgent] = []
    /// server 探测到已安装的 Agent id；旧版 server 不报时为 nil
    public private(set) var installedAgentIds: Set<String>?
    /// 全部开放话题（快照按 Bot、默认话题优先、最近活跃排序）
    public private(set) var threads: [BotThread] = []
    /// 按 Bot ID 分组的私聊开放话题索引（写入话题时派生，值等跳过写入）
    public private(set) var threadsByBot: [String: [BotThread]] = [:]
    /// 项目列表（快照与在线事件统一整表替换）
    public private(set) var projects: [Project] = []
    /// 各项目按需分页加载的已关闭话题（projectId → 已加载列表）
    public private(set) var closedThreadsByProject: [String: [BotThread]] = [:]
    /// 各项目已关闭话题的下一页游标（nil 表示没有更多）
    public private(set) var closedNextCursorByProject: [String: String] = [:]
    /// 已至少完成过一次已关闭话题首页拉取的项目
    public private(set) var loadedClosedProjects: Set<String> = []
    /// 懒创建草稿话题（本地合成 ID → 合成话题，未发出首条消息前不会出现在开放话题列表）
    public private(set) var draftThreads: [String: BotThread] = [:]
    /// 正在由草稿转正并发送首条消息的真实话题 ID：在首个任务事件回流前保持可见，避免侧栏闪烁或误触发删除再插入动画
    public private(set) var promotingThreadIds: Set<String> = []
    /// 全部任务（新的在前）
    public private(set) var tasks: [DispatchTask] = []
    /// Bot 通过 render 创建的 A2UI 交互卡片
    public private(set) var surfaces: [BotSurface] = []
    public private(set) var schedules: [BotSchedule] = []
    /// herdr 上报的各话题运行态
    public private(set) var threadStatuses: [String: BotRuntimeStatus] = [:]
    public private(set) var sessionTitles: [String: String] = [:]
    /// 钩子上报的各话题当前模型名
    public private(set) var botModels: [String: String] = [:]
    /// 服务端探测到的各外部 Agent 可选模型目录
    public private(set) var agentModels: [String: [AgentModelOption]] = [:]
    /// 各话题当前上下文与配额用量
    public private(set) var botUsages: [String: BotUsage] = [:]
    /// 钩子上报的各话题实时过程活动
    public private(set) var threadActivities: [String: BotActivity] = [:]
    /// 各话题运行中的子 Agent 终端
    public private(set) var subagentsByThread: [String: [SubagentTerminalInfo]] = [:]
    public private(set) var imStatuses: [IMChannelKey: IMConnectionState] = [:]
    public private(set) var serverSettings = ServerSettings()
    public private(set) var sharedSkills: [String] = []
    /// 共享技能列表单调版本号：每次 `sharedSkills` 变更递增，供 `@` 目录缓存轻量化校验
    public private(set) var sharedSkillsRevision = 0
    /// 各会话已读游标（旧版 server 未上报时为 nil）
    public private(set) var readCursors: [String: Date]?
    /// server 所在机器是否已安装 Rex（旧版 server 未上报时为 nil）
    public private(set) var isRexInstalled: Bool?
    /// 语音识别是否可用（旧版 server 未上报时为 nil，按不可用处理）
    public private(set) var speechRecognitionAvailable: Bool?
    /// 服务端是否接受 Ogg Opus 语音上传（旧版 server 未上报时为 nil，按 WAV 处理）
    public private(set) var speechAcceptsOggOpus: Bool?
    /// 服务端同步过来的制品列表（覆盖所有 kind，按更新时间倒序）
    public private(set) var artifacts: [ArtifactMeta] = []

    /// 按制品 ID 查找当前服务器同步到镜像的制品元数据（不存在或已删除返回 nil）
    public func artifact(id: String) -> ArtifactMeta? {
        artifacts.first { $0.id == id }
    }

    /// 写入快照能力位（不新增线协议事件，随全量快照与本地缓存回放同步）
    public func applySpeechAcceptsOggOpus(_ value: Bool?) {
        speechAcceptsOggOpus = value
    }

    /// 已拿到当前 server 的首份快照
    public internal(set) var hasLoadedSnapshot = false
    /// 按话题 ID 索引的最近任务，旧的在前
    public private(set) var tasksByConversation: [String: [DispatchTask]] = [:]
    /// 按话题 ID 索引的会话摘要（写入任务时派生，增量事件只重算受影响会话）
    public private(set) var conversationSummaries: [String: ConversationSummary] = [:]
    /// `.taskSteps` 旁路步骤存储（taskId → 最新步骤），不写入观察属性以免触发列表订阅失效
    @ObservationIgnored private var stepOverrides: [String: [TaskStep]] = [:]
    /// 按话题 ID 索引的未读消息数（仅在值真正变化时写入，避免无关刷新触发侧栏/列表重绘）
    public private(set) var unreadCountByConversation: [String: Int] = [:]
    /// 所有话题的未读总数（供 MenuBar 与 Dock / App 角标订阅）
    public private(set) var totalUnreadCount: Int = 0
    /// 私聊对话的未读总数（供 iOS TabBar 与 Mac 侧栏切换器「对话」订阅）
    public private(set) var chatUnreadCount: Int = 0
    /// 活跃项目的未读总数（供 iOS TabBar 与 Mac 侧栏切换器「项目」订阅）
    public private(set) var projectUnreadCount: Int = 0
    /// 按话题 ID 索引的最早进行中任务创建时间（仅在值变化时更新，避免 `status(of:)` 订阅全局 `tasks`）
    public private(set) var earliestPendingByThread: [String: Date] = [:]
    /// 按话题 ID 索引的交互卡片
    private var surfacesByConversation: [String: [BotSurface]] = [:]
    /// `@` 菜单目录缓存键（仅用于命中校验，不触发额外订阅）：用版本号代替整份数组深度比较
    private struct MentionCatalogCacheKey: Equatable {
        let targetId: String?
        let preferences: ClientPreferences
        let sharedSkillsRevision: Int
        /// 显式传入的 Bot 专属技能（本机扫描）才参与比较，缺省时只看共享技能版本号
        let botSkills: [String]?
        let extraTools: [String]
        let botsRevision: Int
    }

    @ObservationIgnored private var mentionCatalogCache: (key: MentionCatalogCacheKey, items: [MentionItem])?

    /// 工具文案最短展示时长到期时递增，驱动思考态刷新回「思考中」
    public internal(set) var activityDisplayTick = 0

    public init() {}

    /// 每个会话里用户最近发的一条消息 id（iOS 分享推荐据此向系统登记会话）
    public var latestUserMessageIds: [String: String] {
        tasksByConversation.compactMapValues { $0.last(where: \.isUserMessage)?.id }
    }

    /// 当前数据导出为快照（存本地缓存用，载入时与 server 快照走同一路径）
    public func snapshot() -> EngineSnapshot {
        EngineSnapshot(
            bots: bots, agents: agents, threads: threads, tasks: tasksWithSteps,
            surfaces: surfaces, schedules: schedules, threadStatuses: threadStatuses,
            sessionTitles: sessionTitles, threadActivities: threadActivities,
            subagentsByThread: subagentsByThread,
            imStatuses: imStatuses, serverSettings: serverSettings, sharedSkills: sharedSkills,
            installedAgentIds: installedAgentIds.map { $0.sorted() },
            readCursors: readCursors,
            isRexInstalled: isRexInstalled,
            botModels: botModels,
            agentModels: agentModels,
            botUsages: botUsages,
            speechRecognitionAvailable: speechRecognitionAvailable,
            artifacts: artifacts,
            projects: projects,
            speechAcceptsOggOpus: speechAcceptsOggOpus
        )
    }

    /// 写入一个事件，返回镜像是否变化（通知、提示类事件不改镜像，返回 false）
    @discardableResult
    public func apply(_ event: EngineEvent) -> Bool {
        switch event {
        case .bots(let next):
            guard bots != next else { return false }
            bots = next
            botsRevision &+= 1
            recomputeUnreadCounts()
        case .agents(let next):
            guard agents != next else { return false }
            agents = next
        case .installedAgents(let next):
            guard installedAgentIds != Set(next) else { return false }
            installedAgentIds = Set(next)
        case .threads(let delta):
            let next = delta.applied(to: threads).filter(\.isOpen)
            removeClosedThreads(ids: Set(delta.upserted.filter(\.isOpen).map(\.id)))
            guard threads != next else { return false }
            threads = next
            if !promotingThreadIds.isEmpty {
                promotingThreadIds.formIntersection(next.map(\.id))
            }
            updateThreadsByBot(from: next)
            recomputeUnreadCounts()
        case .threadsSnapshot(let next):
            let open = next.filter(\.isOpen)
            if !closedThreadsByProject.isEmpty {
                closedThreadsByProject = [:]
                closedNextCursorByProject = [:]
                loadedClosedProjects = []
            }
            guard threads != open else { return false }
            threads = open
            if !promotingThreadIds.isEmpty {
                promotingThreadIds.formIntersection(open.map(\.id))
            }
            updateThreadsByBot(from: open)
            recomputeUnreadCounts()
        case .projects(let nextProjects):
            guard projects != nextProjects else { return false }
            projects = nextProjects
            recomputeUnreadCounts()
        case .tasks(let next):
            guard tasks != next else { return false }
            tasks = next
            let indexed = Self.index(next)
            tasksByConversation = indexed
            if !promotingThreadIds.isEmpty {
                promotingThreadIds.subtract(indexed.keys)
            }
            stepOverrides.removeAll(keepingCapacity: true)
            rebuildConversationSummaries(from: indexed)
            updateEarliestPendingByThread(from: next)
            recomputeUnreadCounts()
        case .tasksChanged(let delta):
            let removed = Set(delta.removedIds)
            var affected = Set(delta.upserted.map(\.conversationId))
            if !removed.isEmpty {
                for task in tasks where removed.contains(task.id) {
                    affected.insert(task.conversationId)
                }
            }
            let next = delta.applied(to: tasks)
            guard tasks != next else { return false }
            tasks = next
            let indexed = Self.index(next)
            tasksByConversation = indexed
            if !promotingThreadIds.isEmpty {
                for id in affected where !(indexed[id]?.isEmpty ?? true) {
                    promotingThreadIds.remove(id)
                }
            }
            for task in delta.upserted { stepOverrides.removeValue(forKey: task.id) }
            for id in delta.removedIds { stepOverrides.removeValue(forKey: id) }
            updateConversationSummaries(for: affected)
            updateEarliestPendingByThread(from: next)
            recomputeUnreadCounts()
        case .taskSteps(let updated):
            guard let index = tasks.firstIndex(where: { $0.id == updated.id }) else { return false }
            let original = tasks[index]
            let currentSteps = stepOverrides[original.id] ?? original.steps
            guard currentSteps != updated.steps else { return false }
            stepOverrides[original.id] = updated.steps
        case .surfaces(let next):
            guard surfaces != next else { return false }
            surfaces = next
            surfacesByConversation = Self.indexSurfaces(next)
            recomputeUnreadCounts()
        case .schedules(let next):
            guard schedules != next else { return false }
            schedules = next
        case .threadStatuses(let next):
            guard threadStatuses != next else { return false }
            threadStatuses = next
        case .sessionTitles(let next):
            guard sessionTitles != next else { return false }
            sessionTitles = next
        case .threadActivities(let next):
            guard threadActivities != next else { return false }
            applyActivities(next)
        case .subagents(let next):
            guard subagentsByThread != next else { return false }
            subagentsByThread = next
        case .imStatuses(let next):
            guard imStatuses != next else { return false }
            imStatuses = next
        case .serverSettings(let next):
            guard serverSettings != next else { return false }
            serverSettings = next
        case .sharedSkills(let next):
            guard sharedSkills != next else { return false }
            sharedSkills = next
            sharedSkillsRevision &+= 1
        case .readCursors(let next):
            guard readCursors != next else { return false }
            readCursors = next
            recomputeUnreadCounts()
        case .rexInstalled(let next):
            guard isRexInstalled != next else { return false }
            isRexInstalled = next
        case .speechRecognitionAvailable(let next):
            guard speechRecognitionAvailable != next else { return false }
            speechRecognitionAvailable = next
        case .artifacts(let next):
            guard artifacts != next else { return false }
            artifacts = next
        case .botModels(let next):
            guard botModels != next else { return false }
            botModels = next
        case .agentModels(let next):
            guard agentModels != next else { return false }
            agentModels = next
        case .botUsages(let next):
            guard botUsages != next else { return false }
            botUsages = next
        case .notify, .clearNotifications, .toast:
            return false
        }
        return true
    }

    // MARK: - 查询

    /// 会话的最近任务（旧的在前，已合并旁路步骤）
    public func tasks(for conversationId: String) -> [DispatchTask] {
        let base = tasksByConversation[conversationId] ?? []
        guard !stepOverrides.isEmpty else { return base }
        return Self.mergingStepOverrides(base, overrides: stepOverrides)
    }

    /// 指定话题的交互卡片
    public func surfaces(for conversationId: String) -> [BotSurface] {
        surfacesByConversation[conversationId] ?? []
    }

    public func surface(id: String) -> BotSurface? {
        surfaces.first { $0.id == id }
    }

    /// 该 Bot 任一话题下等待处理的阻塞卡片
    public func pendingBlockingSurfaces(for bot: Bot) -> [BotSurface] {
        surfaces.filter { $0.botId == bot.id && $0.mode == .blocking && $0.status == .active }
    }

    /// 指定话题等待处理的阻塞卡片
    public func pendingBlockingSurfaces(forThread conversationId: String) -> [BotSurface] {
        (surfacesByConversation[conversationId] ?? []).filter { $0.mode == .blocking && $0.status == .active }
    }

    /// 新建 Bot 可选的 Agent：按 server 探测到已安装的列出；旧版 server 不报时退回已有 Bot 在用的（一定可用），还没有 Bot 时列出全部
    public var creatableAgents: [ExternalAgent] {
        if let installedAgentIds { return agents.filter { installedAgentIds.contains($0.id) } }
        let usedIds = Set(bots.map(\.agentId))
        let used = agents.filter { usedIds.contains($0.id) }
        return used.isEmpty ? agents : used
    }

    /// Bot 详情可切换的 Agent：server 探测到已安装的 + 当前在用的（当前 Agent 未安装或探测超时也要保留选中项）；
    /// server 还没报已安装集合时列出全部，避免本机探测未完成时选择器只剩当前一项被禁用
    public func switchableAgents(for bot: Bot) -> [ExternalAgent] {
        guard let installedAgentIds else { return agents }
        return agents.filter { installedAgentIds.contains($0.id) || $0.id == bot.agentId }
    }

    /// 按运行平台与 Rex 安装状态决定应展示的会话终端入口：
    /// - Mac 可传入本机探测结果 `localRexInstalled`，缺省取 server 同步值
    /// - iOS 仅依据 server 同步值，无 Rex 时返回 nil
    public func sessionTerminalEntry(
        platform: SessionTerminalEntry.Platform,
        localRexInstalled: Bool? = nil
    ) -> SessionTerminalEntry? {
        SessionTerminalEntry.resolve(
            isRexInstalled: localRexInstalled ?? (isRexInstalled == true),
            platform: platform
        )
    }

    /// 指定话题下运行中的子 Agent 终端
    public func subagents(forThread conversationId: String) -> [SubagentTerminalInfo] {
        subagentsByThread[conversationId] ?? []
    }

    /// 该 Bot 任一话题下运行中的子 Agent 终端
    public func subagents(for bot: Bot) -> [SubagentTerminalInfo] {
        threads.filter { $0.botId == bot.id }.flatMap { subagentsByThread[$0.id] ?? [] }
    }

    /// 指定话题下正在等待用户确认的子代理
    public func blockedSubagents(forThread threadId: String) -> [SubagentTerminalInfo] {
        subagents(forThread: threadId).filter(\.isWaitingForUser)
    }

    /// 指定话题下正在工作的子代理
    public func workingSubagents(forThread threadId: String) -> [SubagentTerminalInfo] {
        subagents(forThread: threadId).filter(\.isWorking)
    }

    /// 指定话题下阻塞子代理的一句话摘要（空时返回 nil）
    public func subagentBlockedSummary(forThread threadId: String) -> String? {
        let blocked = blockedSubagents(forThread: threadId)
        guard !blocked.isEmpty else { return nil }
        if blocked.count == 1 {
            if let detail = blocked[0].blockedDetailText {
                return L("子代理等你确认：\(detail)", "Subagent needs input: \(detail)")
            }
            return L("子代理等你确认", "Subagent needs input")
        }
        return L("\(blocked.count) 个子代理等你确认", "\(blocked.count) subagents need input")
    }

    /// 指定话题下工作子代理的一句话摘要（空时返回 nil）
    public func subagentWorkingSummary(forThread threadId: String) -> String? {
        let working = workingSubagents(forThread: threadId)
        guard !working.isEmpty else { return nil }
        if working.count == 1 {
            let activity = working[0].workingActivityText ?? L("思考中", "Thinking")
            return L("子代理：\(activity)", "Subagent: \(activity)")
        }
        return L("\(working.count) 个子代理工作中", "\(working.count) subagents working")
    }

    /// 列表头像徽标状态：只聚合私聊话题（不含项目话题），子代理阻塞 / 工作也计入
    public func listBadgeState(for bot: Bot) -> BotRuntimeState {
        let ownThreads = threads(for: bot.id)
        let threadIds = ownThreads.isEmpty ? [bot.id] : ownThreads.map(\.id)
        let mainState = status(of: bot).state
        if mainState == .blocked || threadIds.contains(where: { !blockedSubagents(forThread: $0).isEmpty }) {
            return .blocked
        }
        if mainState == .working || mainState == .running
            || threadIds.contains(where: { earliestPendingByThread[$0] != nil || !workingSubagents(forThread: $0).isEmpty }) {
            return .working
        }
        return mainState
    }

    public func agent(for bot: Bot) -> ExternalAgent? {
        agent(for: bot.agentId)
    }

    public func agent(for id: String) -> ExternalAgent? {
        agents.first { $0.id == id }
    }

    public var activeTaskCount: Int {
        tasks.filter { $0.status.isPending }.count
    }

    /// 全局长期 Bot 列表：项目角色（`projectId` 非空）不进入全局侧栏与长期 Bot 列表
    public var longTermBots: [Bot] {
        bots.filter { $0.projectId == nil }
    }

    /// 侧栏 Bot id 的基础顺序（展示排序见 `sortedRailIds`），只含长期 Bot
    public var railIds: [String] {
        longTermBots.map(\.id)
    }

    /// 未读统计使用的话题分组：私聊开放话题与活跃项目开放话题（排除归档中 / 已归档项目与系统后台话题）；
    /// 话题列表尚未到达时私聊回退长期 Bot 默认话题
    private var unreadThreadGroups: (chats: [String], projects: [String]) {
        var chatIds: Set<String> = []
        var projectIds: Set<String> = []
        for thread in threads where !thread.isSystemBackground {
            if let projectId = thread.projectId {
                if project(id: projectId)?.status == .active {
                    projectIds.insert(thread.id)
                }
            } else {
                chatIds.insert(thread.id)
            }
        }
        if threads.isEmpty {
            for bot in longTermBots { chatIds.insert(bot.id) }
        }
        return (Array(chatIds), Array(projectIds))
    }

    /// Bot 当前生效模型的精简展示摘要（优先用户配置 `bot.model`，未配置时回退运行时上报 `botModels[bot.id]`）
    public func modelSummary(for bot: Bot) -> BotModelSummary? {
        let supportsEffort = agent(for: bot)?.integration.supportsEffort ?? true
        return BotModelSummary.resolve(
            configuredModel: bot.model,
            reportedModel: botModels[bot.id],
            catalog: agentModels[bot.agentId] ?? [],
            configuredEffort: bot.effort,
            supportsEffort: supportsEffort
        )
    }

    /// 指定话题的展示状态：有进行中任务时立即显示为工作中，并补上钩子上报的实时动作
    public func status(of thread: BotThread, bot: Bot? = nil) -> BotRuntimeStatus {
        let reported = threadStatuses[thread.id] ?? .offline
        let earliestPendingAt = earliestPendingByThread[thread.id]
        let hasPendingTasks = earliestPendingAt != nil
        let agent = (bot ?? bots.first { $0.id == thread.botId }).flatMap(agent(for:))
        var activity: BotActivity?
        if (hasPendingTasks || reported.state == .working), reported.state != .offline, reported.state != .blocked,
           let fresh = freshActivity(for: thread.id, earliestPendingAt: earliestPendingAt) {
            activity = fresh
        }
        return reported.resolving(
            hasPendingTasks: hasPendingTasks,
            agentIntegration: agent?.integration,
            agentName: agent?.name,
            activity: activity
        )
    }

    /// 指定话题 ID 的展示状态（找不到话题时回退离线）
    public func status(ofThread threadId: String) -> BotRuntimeStatus {
        guard let thread = thread(id: threadId) else {
            return threadStatuses[threadId] ?? BotRuntimeStatus(state: .offline)
        }
        return status(of: thread)
    }

    /// 指定话题当前实时步骤号（仅会话内思考行展示；无进行中任务或活动过期时返回 nil）
    public func activityStep(forThread threadId: String) -> Int? {
        let reported = threadStatuses[threadId] ?? .offline
        let earliestPendingAt = earliestPendingByThread[threadId]
        let hasPendingTasks = earliestPendingAt != nil
        guard hasPendingTasks || reported.state == .working, reported.state != .offline, reported.state != .blocked else { return nil }
        return freshActivity(for: threadId, earliestPendingAt: earliestPendingAt)?.step
    }

    /// Bot 的汇总展示状态：任一话题阻塞或工作中即视为忙态，用于头像忙闲徽标
    public func status(of bot: Bot) -> BotRuntimeStatus {
        let ownThreads = threads(for: bot.id)
        guard !ownThreads.isEmpty else {
            return threadStatuses[bot.id] ?? .init(state: .offline)
        }
        let statuses = ownThreads.map { status(of: $0, bot: bot) }
        if let blocked = statuses.first(where: { $0.state == .blocked }) { return blocked }
        if let working = statuses.first(where: { $0.state == .working || $0.state == .running }) { return working }
        if let idle = statuses.first(where: { $0.state == .idle }) { return idle }
        return statuses.first ?? .init(state: .offline)
    }

    /// 按话题 ID 重算最早进行中任务时间；结果未变时不写入，避免无关任务变动触发侧栏与顶栏重绘
    private func updateEarliestPendingByThread(from list: [DispatchTask]) {
        var next: [String: Date] = [:]
        for task in list where task.status.isPending {
            let key = task.conversationId
            if let existing = next[key] {
                if task.createdAt < existing { next[key] = task.createdAt }
            } else {
                next[key] = task.createdAt
            }
        }
        if earliestPendingByThread != next {
            earliestPendingByThread = next
        }
    }

    /// 重算各会话的未读消息数、分类未读数与总数；值未变时不写入，维持细粒度 Observation 隔离
    private func recomputeUnreadCounts() {
        guard let cursors = readCursors else {
            if !unreadCountByConversation.isEmpty { unreadCountByConversation = [:] }
            if chatUnreadCount != 0 { chatUnreadCount = 0 }
            if projectUnreadCount != 0 { projectUnreadCount = 0 }
            if totalUnreadCount != 0 { totalUnreadCount = 0 }
            return
        }
        let groups = unreadThreadGroups
        var nextByConversation: [String: Int] = [:]
        var chatsTotal = 0
        var projectsTotal = 0
        for id in groups.chats {
            guard let cursor = cursors[id] else { continue }
            let count = UnreadCalculator.unreadCount(
                for: id,
                tasks: tasks(for: id),
                surfaces: surfaces(for: id),
                readCursor: cursor
            )
            if count > 0 {
                nextByConversation[id] = count
                chatsTotal += count
            }
        }
        for id in groups.projects {
            guard let cursor = cursors[id] else { continue }
            let count = UnreadCalculator.unreadCount(
                for: id,
                tasks: tasks(for: id),
                surfaces: surfaces(for: id),
                readCursor: cursor
            )
            if count > 0 {
                nextByConversation[id] = count
                projectsTotal += count
            }
        }
        let total = chatsTotal + projectsTotal
        if unreadCountByConversation != nextByConversation {
            unreadCountByConversation = nextByConversation
        }
        if chatUnreadCount != chatsTotal {
            chatUnreadCount = chatsTotal
        }
        if projectUnreadCount != projectsTotal {
            projectUnreadCount = projectsTotal
        }
        if totalUnreadCount != total {
            totalUnreadCount = total
        }
    }

    // MARK: - 已读 / 未读查询与乐观更新

    /// 指定话题当前的未读条数
    public func unreadCount(for conversationId: String) -> Int {
        unreadCountByConversation[conversationId] ?? 0
    }

    /// 该 Bot 全部开放话题的未读总数（含默认话题）
    public func unreadCount(forBot bot: Bot) -> Int {
        let ids = Set([bot.id] + threads(for: bot.id).map(\.id))
        return ids.reduce(0) { $0 + (unreadCountByConversation[$1] ?? 0) }
    }

    /// 指定会话当前的已读游标
    public func readCursor(for conversationId: String) -> Date? {
        readCursors?[conversationId]
    }

    /// 指定会话是否存在可计未读的历史事件（用于控制菜单是否展示「标为未读」）
    public func canMarkUnread(_ conversationId: String) -> Bool {
        guard unreadCount(for: conversationId) == 0 else { return false }
        return UnreadCalculator.latestEventDate(
            for: conversationId,
            tasks: tasks(for: conversationId),
            surfaces: surfaces(for: conversationId)
        ) != nil
    }

    /// 指定会话当前未读事件中最新一条的时间戳
    public func latestUnreadEventDate(for conversationId: String) -> Date? {
        UnreadCalculator.latestUnreadEventDate(
            for: conversationId,
            tasks: tasks(for: conversationId),
            surfaces: surfaces(for: conversationId),
            readCursor: readCursor(for: conversationId)
        )
    }

    /// 乐观推进本地已读游标（单调前进，返回是否发生变化）
    @discardableResult
    public func markReadLocally(conversationId: String, at date: Date) -> Bool {
        var next = readCursors ?? [:]
        if let current = next[conversationId], date <= current { return false }
        next[conversationId] = date
        readCursors = next
        recomputeUnreadCounts()
        return true
    }

    /// 乐观回退本地已读游标以手动标为未读（无可计事件时返回 false）
    @discardableResult
    public func markUnreadLocally(conversationId: String) -> Bool {
        guard let rollback = UnreadCalculator.unreadRollbackCursor(
            for: conversationId,
            tasks: tasks(for: conversationId),
            surfaces: surfaces(for: conversationId)
        ) else { return false }
        var next = readCursors ?? [:]
        next[conversationId] = rollback
        readCursors = next
        recomputeUnreadCounts()
        return true
    }

    // MARK: - 内部

    private func freshActivity(for threadId: String, earliestPendingAt: Date?) -> BotActivity? {
        guard let activity = threadActivities[threadId] else { return nil }
        guard Date().timeIntervalSince(activity.updatedAt) <= BotActivityBridge.staleThresholdSeconds else { return nil }
        if let earliestPendingAt, activity.updatedAt < earliestPendingAt.addingTimeInterval(-1) {
            return nil
        }
        return activity
    }

    /// 刚结束的工具文案保留到最短展示时长后，再刷新回「思考中」
    private func applyActivities(_ next: [String: BotActivity]) {
        let previous = threadActivities
        threadActivities = next
        for (threadId, latest) in next where previous[threadId] != latest && latest.kind == .thinking && latest.previousKind != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(BotActivityBridge.minimumToolDisplaySeconds))
                guard let self, self.threadActivities[threadId] == latest else { return }
                self.activityDisplayTick &+= 1
            }
        }
    }

    /// 合并旁路步骤到任务数组（按需复制任务，不修改原数组）
    private static func mergingStepOverrides(_ tasks: [DispatchTask], overrides: [String: [TaskStep]]) -> [DispatchTask] {
        var merged = tasks
        var changed = false
        for index in merged.indices {
            guard let steps = overrides[merged[index].id], merged[index].steps != steps else { continue }
            merged[index].steps = steps
            changed = true
        }
        return changed ? merged : tasks
    }

    /// 合并旁路步骤后的全量任务（供快照缓存导出）
    private var tasksWithSteps: [DispatchTask] {
        guard !stepOverrides.isEmpty else { return tasks }
        return Self.mergingStepOverrides(tasks, overrides: stepOverrides)
    }

    /// 重算按 Bot 分组的私聊开放话题索引，值未变化时不写入
    private func updateThreadsByBot(from list: [BotThread]) {
        let next = Self.indexThreadsByBot(list)
        if threadsByBot != next { threadsByBot = next }
    }

    /// 按 botId 汇总开放、非项目、非系统后台的私聊话题
    static func indexThreadsByBot(_ threads: [BotThread]) -> [String: [BotThread]] {
        var grouped: [String: [BotThread]] = [:]
        for thread in threads where thread.isOpen && thread.projectId == nil && !thread.isSystemBackground {
            grouped[thread.botId, default: []].append(thread)
        }
        return grouped
    }

    /// 重算指定会话的摘要（无任务则移除），值相等时不写入
    private func updateConversationSummaries(for conversationIds: Set<String>) {
        guard !conversationIds.isEmpty else { return }
        var next = conversationSummaries
        var changed = false
        for id in conversationIds {
            let list = tasksByConversation[id] ?? []
            if list.isEmpty {
                if next.removeValue(forKey: id) != nil { changed = true }
            } else {
                let summary = Self.makeConversationSummary(from: list)
                if next[id] != summary {
                    next[id] = summary
                    changed = true
                }
            }
        }
        if changed { conversationSummaries = next }
    }

    /// 全量任务事件时整表重建会话摘要，值相等时不写入
    private func rebuildConversationSummaries(from indexed: [String: [DispatchTask]]) {
        var next: [String: ConversationSummary] = [:]
        next.reserveCapacity(indexed.count)
        for (id, list) in indexed where !list.isEmpty {
            next[id] = Self.makeConversationSummary(from: list)
        }
        if conversationSummaries != next { conversationSummaries = next }
    }

    /// 由会话任务窗口（旧的在前）派生列表摘要
    static func makeConversationSummary(from tasks: [DispatchTask]) -> ConversationSummary {
        ConversationSummary(
            previewText: ConversationPreview.previewText(for: tasks),
            lastActivityAt: tasks.last.map { $0.reply?.createdAt ?? $0.createdAt }
        )
    }

    /// 按会话分组，每组保留最近若干条并按时间正序
    static func index(_ tasks: [DispatchTask]) -> [String: [DispatchTask]] {
        var grouped: [String: [DispatchTask]] = [:]
        for task in tasks {
            let key = task.conversationId
            if grouped[key, default: []].count < visibleHistoryLimit {
                grouped[key, default: []].append(task)
            }
        }
        return grouped.mapValues { $0.reversed() }
    }

    /// 按所属话题分组交互卡片
    static func indexSurfaces(_ surfaces: [BotSurface]) -> [String: [BotSurface]] {
        Dictionary(grouping: surfaces, by: \.conversationId)
    }
}

extension EngineSnapshot {
    /// 按事件拆开，与增量事件走同一写入路径（线程按快照整表替换）
    public var events: [EngineEvent] {
        [
            .serverSettings(serverSettings), .agents(agents), .threadsSnapshot(threads),
            .projects(projects), .bots(bots),
            .tasks(tasks), .surfaces(surfaces), .schedules(schedules), .threadStatuses(threadStatuses),
            .sessionTitles(sessionTitles), .threadActivities(threadActivities), .subagents(subagentsByThread),
            .imStatuses(imStatuses), .sharedSkills(sharedSkills)
        ] + (installedAgentIds.map { [.installedAgents($0)] } ?? [])
            + (readCursors.map { [.readCursors($0)] } ?? [])
            + (isRexInstalled.map { [.rexInstalled($0)] } ?? [])
            + (speechRecognitionAvailable.map { [.speechRecognitionAvailable($0)] } ?? [])
            + (artifacts.map { [.artifacts($0)] } ?? [])
            + (botModels.map { [.botModels($0)] } ?? [])
            + (agentModels.map { [.agentModels($0)] } ?? [])
            + (botUsages.map { [.botUsages($0)] } ?? [])
    }
}

/// 对话对象：某个 Bot 的一条开放话题。每条话题复用同一套对话面板、对话流、输入框与独立窗口，
/// 会话 id（草稿、上下文、对话模型、窗口的键）为 threadId（默认话题等于 botId）
public struct ChatTarget: Equatable, Identifiable, Sendable {
    public let bot: Bot
    public let thread: BotThread

    public var id: String { thread.id }
    public var botId: String { bot.id }
    public var name: String { bot.name }

    public init(bot: Bot, thread: BotThread) {
        self.bot = bot
        self.thread = thread
    }
}

extension EngineMirror {
    /// 按话题 ID 找对话对象；话题已被移除时回退 Bot 默认话题
    public func target(for id: String) -> ChatTarget? {
        if let thread = thread(id: id) {
            guard let bot = bots.first(where: { $0.id == thread.botId }) else { return nil }
            return ChatTarget(bot: bot, thread: thread)
        }
        guard let bot = bots.first(where: { $0.id == id }) else { return nil }
        if let thread = defaultThread(for: bot) {
            return ChatTarget(bot: bot, thread: thread)
        }
        // 话题列表尚未到达或来自旧缓存时，用 Bot 字段拼出默认话题兜底
        let fallback = BotThread(
            id: bot.id,
            botId: bot.id,
            title: bot.name,
            kind: .default
        )
        return ChatTarget(bot: bot, thread: fallback)
    }

    /// Bot 的默认话题
    public func defaultThread(for bot: Bot) -> BotThread? {
        threads.first { $0.botId == bot.id && $0.isDefault } ?? threads.first { $0.botId == bot.id }
    }

    /// 指定话题的展示目标
    public func target(for thread: BotThread) -> ChatTarget? {
        bots.first { $0.id == thread.botId }.map { ChatTarget(bot: $0, thread: thread) }
    }

    public func thread(id: String) -> BotThread? {
        if let open = threads.first(where: { $0.id == id }) { return open }
        for list in closedThreadsByProject.values {
            if let closed = list.first(where: { $0.id == id }) { return closed }
        }
        return draftThreads[id]
    }

    /// 是否为本地懒创建草稿话题
    public func isDraftThread(_ id: String) -> Bool {
        draftThreads[id] != nil
    }

    /// 指定会话是否允许重命名（非主会话、非本地草稿、处于开放状态，且项目会话要求项目活跃）
    public func canRenameThread(_ thread: BotThread) -> Bool {
        guard !thread.isDefault, !thread.isDraft, thread.isOpen else { return false }
        if let projectId = thread.projectId {
            return project(id: projectId)?.status == .active
        }
        return true
    }

    /// 创建本地草稿话题并登记到镜像（不产生任何服务端话题）
    public func beginDraftThread(projectId: String, botId: String) -> BotThread {
        let draft = BotThread(
            id: BotThread.draftIdPrefix + UUID().uuidString.lowercased(),
            botId: botId,
            projectId: projectId,
            title: L("新会话", "New Session"),
            kind: .user,
            status: .open
        )
        draftThreads[draft.id] = draft
        return draft
    }

    /// 丢弃本地草稿话题（未发送直接返回时清理）
    public func discardDraftThread(id: String) {
        draftThreads.removeValue(forKey: id)
    }

    /// 标记真实话题处于草稿转正发送窗口，直到首个任务事件回流或发送失败清理
    public func beginPromotingThread(id: String) {
        promotingThreadIds.insert(id)
    }

    /// 结束真实话题的草稿转正窗口（发送失败时回退清理）
    public func endPromotingThread(id: String) {
        promotingThreadIds.remove(id)
    }

    /// 写入一页已关闭话题（append 为真时按游标续接并去重）
    public func applyClosedThreads(projectId: String, threads: [BotThread], nextCursor: String?, append: Bool) {
        if append {
            var merged = closedThreadsByProject[projectId] ?? []
            let existing = Set(merged.map(\.id))
            merged.append(contentsOf: threads.filter { !existing.contains($0.id) })
            closedThreadsByProject[projectId] = merged
        } else {
            closedThreadsByProject[projectId] = threads
        }
        if let nextCursor, !nextCursor.isEmpty {
            closedNextCursorByProject[projectId] = nextCursor
        } else {
            closedNextCursorByProject.removeValue(forKey: projectId)
        }
        loadedClosedProjects.insert(projectId)
    }

    /// 新关闭的话题写入已关闭缓存（仅在该项目已加载过已关闭列表时追加，避免误标为已加载）
    public func recordClosedThread(_ thread: BotThread, projectId: String) {
        guard loadedClosedProjects.contains(projectId) else { return }
        var list = closedThreadsByProject[projectId] ?? []
        list.removeAll { $0.id == thread.id }
        list.insert(thread, at: 0)
        closedThreadsByProject[projectId] = list
    }

    /// 从已关闭缓存移除已重新打开的话题
    public func removeClosedThread(id: String, projectId: String? = nil) {
        if let projectId {
            closedThreadsByProject[projectId]?.removeAll { $0.id == id }
            return
        }
        for key in closedThreadsByProject.keys {
            closedThreadsByProject[key]?.removeAll { $0.id == id }
        }
    }

    /// 从全部项目的已关闭缓存移除指定话题集合（重新打开时由 threads 事件驱动）
    private func removeClosedThreads(ids: Set<String>) {
        guard !ids.isEmpty, !closedThreadsByProject.isEmpty else { return }
        for key in closedThreadsByProject.keys {
            closedThreadsByProject[key]?.removeAll { ids.contains($0.id) }
        }
    }

    /// 该 Bot 的私聊开放话题（项目话题与系统后台话题不进入私聊未读、忙闲、排序与切换列表）
    public func threads(for botId: String) -> [BotThread] {
        threadsByBot[botId] ?? []
    }

    /// 话题切换入口只服务私聊：项目话题与系统后台话题一律不提供（项目话题统一在项目主页管理）
    public func allowsThreadSwitching(threadId: String) -> Bool {
        guard let thread = thread(id: threadId) else { return false }
        return thread.projectId == nil && !thread.isSystemBackground
    }

    /// 会话所属项目：项目话题或项目角色默认话题返回项目 ID，私聊与未知历史会话返回 nil
    public func projectId(forConversation conversationId: String) -> String? {
        if let projectId = thread(id: conversationId)?.projectId, !projectId.isEmpty { return projectId }
        return bots.first(where: { $0.id == conversationId })?.projectId
    }

    /// 是否为系统后台话题（非项目的定时任务或派单），不参与对话与项目搜索
    public func isSystemBackgroundConversation(_ conversationId: String) -> Bool {
        thread(id: conversationId)?.isSystemBackground ?? false
    }

    /// 可运行话题：私聊话题与所属项目为 active 的项目话题（归档中 / 已归档项目话题只读，不参与未读、忙闲与预挂载）
    public var runnableThreads: [BotThread] {
        threads.filter { isThreadWritable($0) && !$0.isSystemBackground }
    }

    /// 话题是否可写：开放且为私聊，或所属项目为 active
    public func isThreadWritable(_ thread: BotThread) -> Bool {
        guard thread.isOpen else { return false }
        guard let projectId = thread.projectId else { return true }
        return project(id: projectId)?.status == .active
    }

    /// 该 Bot 的开放话题排序：默认话题置顶，其余按最近活跃倒序
    public func openThreads(for botId: String) -> [BotThread] {
        threads(for: botId).sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            if lhs.lastActiveAt != rhs.lastActiveAt { return lhs.lastActiveAt > rhs.lastActiveAt }
            return lhs.id < rhs.id
        }
    }

    /// 该 Bot 的开放话题展示目标（默认话题置顶，其余按最近活跃倒序）
    public func openTargets(for bot: Bot) -> [ChatTarget] {
        openThreads(for: bot.id).map { ChatTarget(bot: bot, thread: $0) }
    }
}

extension EngineMirror {
    /// 已开启协作能力的 Bot
    public var collaborativeBots: [Bot] {
        bots.filter { $0.isToolGroupEnabled(.collaboration) }
    }

    /// 输入框 @ 菜单目录（Mac 与 iOS 共用）：
    /// 列其他全部 Bot、能力与技能；当前 Bot 未开启协作时其余 Bot 均标记为禁用态，否则未开启协作的目标 Bot 标记为禁用态；
    /// 能力项在设置里关掉或当前 Bot 关了对应工具组（苹果服务、记忆）时不列出
    /// - Parameter botSkills: 该 Bot 专属技能（Mac 本机扫描），缺省用共享技能
    public func mentionCatalog(for target: ChatTarget?, botSkills: [String]? = nil, preferences: ClientPreferences = ClientPreferences()) -> [MentionItem] {
        let resolvedSkills = botSkills ?? sharedSkills
        let extraTools = target?.bot.enabledMCPs ?? []
        let cacheKey = MentionCatalogCacheKey(
            targetId: target?.id,
            preferences: preferences,
            sharedSkillsRevision: sharedSkillsRevision,
            botSkills: botSkills,
            extraTools: extraTools,
            botsRevision: botsRevision
        )
        if let cached = mentionCatalogCache, cached.key == cacheKey {
            return cached.items
        }

        let targetDisabledReason = L("未开启协作", "Collaboration disabled")
        let bot = target?.bot
        let currentBotDisabled = bot.map { !$0.isToolGroupEnabled(.collaboration) } ?? false
        let currentDisabledReason = L("当前 Bot 未开启协作", "Collaboration disabled for current Bot")
        let otherBots = bots
            .filter { $0.id != bot?.id }
            .map { candidate in
                let reason: String?
                if currentBotDisabled {
                    reason = currentDisabledReason
                } else if !candidate.isToolGroupEnabled(.collaboration) {
                    reason = targetDisabledReason
                } else {
                    reason = nil
                }
                return MentionParser.BotCandidate(
                    id: candidate.id,
                    name: candidate.name,
                    summary: candidate.summary,
                    disabledReason: reason
                )
            }
        let built = MentionParser.buildCatalog(
            preferences: preferences,
            skills: resolvedSkills,
            extraTools: extraTools,
            botCandidates: otherBots,
            disabledToolGroups: bot?.disabledToolGroups ?? []
        )
        mentionCatalogCache = (cacheKey, built)
        return built
    }
}

/// 定时任务与后台定时会话的聚合告警级别（Mac 与 iOS 顶栏胶囊共用）
public enum ScheduleAlertLevel: Equatable, Sendable {
    /// 存在失败的定时任务或后台定时会话等待确认
    case warning
    /// 后台定时会话上报异常错误
    case error
}

extension EngineMirror {
    /// 该 Bot 的 Bot 级定时任务（严格排除项目定时任务）
    public func schedules(for bot: Bot) -> [BotSchedule] {
        schedules.filter { $0.botId == bot.id && $0.projectId == nil }
    }

    /// 指定项目的项目定时任务
    public func schedules(forProject projectId: String) -> [BotSchedule] {
        schedules.filter { $0.projectId == projectId }
    }

    /// 独立定时任务后台会话在线时的运行态（会话未启动或已回收时为 nil）
    public func onlineScheduleSessionStatus(for schedule: BotSchedule) -> BotRuntimeStatus? {
        let key = schedule.threadId ?? schedule.id
        return threadStatuses[key].flatMap { $0.state == .offline ? nil : $0 }
    }

    /// 解析指定定时任务当前应展示在行尾的运行态快照（独立任务看自己的话题，主会话任务按 `activeScheduleId` 匹配）
    public func activeRuntimeStatus(for schedule: BotSchedule, of bot: Bot) -> BotRuntimeStatus? {
        switch schedule.sessionMode {
        case .isolated:
            let key = schedule.threadId ?? schedule.id
            guard let status = threadStatuses[key],
                  Self.isDisplayableScheduleStatus(status) else { return nil }
            return status
        case .main:
            let key = schedule.threadId ?? bot.id
            guard let status = threadStatuses[key],
                  status.activeScheduleId == schedule.id,
                  Self.isDisplayableScheduleStatus(status) else { return nil }
            return status
        }
    }

    /// 是否存在需要在定时任务行右侧展示的活跃或异常状态
    private static func isDisplayableScheduleStatus(_ status: BotRuntimeStatus) -> Bool {
        switch status.state {
        case .working, .running, .blocked:
            return true
        case .idle:
            return ScheduleAlertTracker.normalizedErrorMessage(from: status) != nil
        case .offline:
            return false
        }
    }

    /// 指定 Bot 当前已启用的 Bot 级定时任务数（驱动两端顶栏角标）
    public func enabledScheduleCount(for bot: Bot) -> Int {
        schedules(for: bot).reduce(0) { count, item in
            count + (item.enabled ? 1 : 0)
        }
    }

    /// 该 Bot 各独立 Bot 级定时任务话题的运行态
    private func scheduleSessionStatusList(of bot: Bot) -> [BotRuntimeStatus] {
        schedules(for: bot).compactMap { schedule in
            guard schedule.sessionMode == .isolated else { return nil }
            return threadStatuses[schedule.threadId ?? schedule.id]
        }
    }

    /// 聚合判断该 Bot 的定时任务或其后台会话是否存在需要感知的异常
    public func scheduleAlertLevel(for bot: Bot) -> ScheduleAlertLevel? {
        let sessionStatuses = scheduleSessionStatusList(of: bot)
        if sessionStatuses.contains(where: { ScheduleAlertTracker.normalizedErrorMessage(from: $0) != nil }) {
            return .error
        }
        if sessionStatuses.contains(where: { $0.state == .blocked }) {
            return .warning
        }
        let hasFailedSchedule = schedules(for: bot).contains { item in
            if case .failed = item.lastStatus { return true }
            return false
        }
        return hasFailedSchedule ? .warning : nil
    }

    /// 顶栏胶囊辅助说明中展示的定时任务异常补充提示
    public func scheduleAlertSummary(for bot: Bot) -> String? {
        var parts: [String] = []
        let sessionStatuses = scheduleSessionStatusList(of: bot)
        if sessionStatuses.contains(where: { $0.state == .blocked }) {
            parts.append(L("后台定时会话等待确认", "Schedule session needs input"))
        } else if sessionStatuses.contains(where: { ScheduleAlertTracker.normalizedErrorMessage(from: $0) != nil }) {
            parts.append(L("后台定时会话异常", "Schedule session error"))
        }
        let failedCount = schedules(for: bot).reduce(0) { count, item in
            guard case .failed = item.lastStatus else { return count }
            return count + 1
        }
        if failedCount > 0 {
            parts.append(L("\(failedCount) 个定时任务触发失败", "\(failedCount) scheduled task(s) failed"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 指定话题是否处于忙态：存在未完成任务、运行态为工作中 / 待处理，或存在活跃子代理
    public func isThreadBusy(_ threadId: String) -> Bool {
        if tasks(for: threadId).contains(where: { $0.status.isPending }) {
            return true
        }
        let state = status(ofThread: threadId).state
        if state == .working || state == .blocked { return true }
        return !blockedSubagents(forThread: threadId).isEmpty || !workingSubagents(forThread: threadId).isEmpty
    }

    /// Bot 是否处于忙态：任一开放话题处于忙态（含默认话题回退）
    public func isBotBusy(_ bot: Bot) -> Bool {
        let ids = threads(for: bot.id).map(\.id)
        if ids.isEmpty { return isThreadBusy(bot.id) }
        return ids.contains { isThreadBusy($0) }
    }

    /// 切换 Agent 会结束该 Bot 现有全部话题会话（含项目话题），需先让用户确认
    public func switchingAgentEndsConversation(_ bot: Bot) -> Bool {
        threads.filter { $0.botId == bot.id }.contains { status(of: $0).state != .offline || !tasks(for: $0.id).isEmpty }
            || !tasks(for: bot.id).isEmpty
    }

    /// 该 Bot 任一话题下是否存在运行中的子代理
    public func hasSubagents(_ bot: Bot) -> Bool {
        !subagents(for: bot).isEmpty
    }

    /// 指定话题是否存在运行中的子代理
    public func hasSubagents(forThread conversationId: String) -> Bool {
        !subagents(forThread: conversationId).isEmpty
    }

    /// 新话题操作是否应新建：当前话题须开放且可写（所属项目为 active）；已是空非默认话题时停留不重复新建
    public func shouldStartNewThread(from threadId: String?) -> Bool {
        guard let threadId else { return true }
        guard let thread = thread(id: threadId), isThreadWritable(thread) else { return false }
        return thread.isDefault || !tasks(for: threadId).isEmpty
    }

    /// 指定会话是否可清空上下文：仅可写的非项目默认话题、非忙态，且仍存在可清空的上下文时允许
    public func canClearContext(forThread conversationId: String) -> Bool {
        guard let target = target(for: conversationId),
              target.thread.isDefault,
              target.thread.projectId == nil,
              isThreadWritable(target.thread),
              !isThreadBusy(target.thread.id) else { return false }
        // 已绑定外部会话或运行中的话题仍有上下文
        let hasActiveSession = target.thread.session.state != .none
            || !target.thread.session.externalId.isEmpty
            || status(of: target.thread).state != .offline
        // 最近一条任务不是清空标记，说明清空后又有了新消息
        let hasContextAfterLastReset = tasks(for: target.thread.id).last.map { $0.status != .contextReset } ?? false
        return hasActiveSession || hasContextAfterLastReset
    }
}

extension Bot {
    /// 按编辑后的名称与简介生成新资料；名称为空或没有变化时返回 nil
    public func updatingProfile(name: String, summary: String) -> Bot? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextSummary = summary.isEmpty ? nil : summary
        guard !name.isEmpty, name != self.name || nextSummary != self.summary else { return nil }
        var updated = self
        updated.name = name
        updated.summary = nextSummary
        return updated
    }
}

extension EngineMirror {
    /// 话题是否已置顶（置顶状态落盘在所属 Bot 上）
    public func isPinned(_ conversationId: String) -> Bool {
        let botId = thread(id: conversationId)?.botId ?? conversationId
        return bots.first(where: { $0.id == botId })?.isPinned ?? false
    }

    /// 话题最近一次动静时间（直接查写入时派生的摘要索引）
    public func lastActivity(for conversationId: String) -> Date? {
        conversationSummaries[conversationId]?.lastActivityAt
    }

    /// Bot 任一话题最近一次动静时间（侧栏 Bot 排序用，直接查摘要索引）
    public func lastActivity(forBot bot: Bot) -> Date? {
        let ids = [bot.id] + threads(for: bot.id).map(\.id)
        return ids.compactMap { conversationSummaries[$0]?.lastActivityAt }.max()
    }

    /// 跨端统一的会话排序规则（单服与多服混排共用）：置顶优先，组内按最近更新时间倒序，无消息或同时间保持原顺序
    public static func sortConversations<Item>(
        _ items: [Item],
        isPinned: (Item) -> Bool,
        lastActivity: (Item) -> Date?
    ) -> [Item] {
        let entries: [(item: Item, index: Int, pinned: Bool, lastActivity: Date?)] = items.enumerated().map { index, item in
            (item: item, index: index, pinned: isPinned(item), lastActivity: lastActivity(item))
        }
        return entries.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            switch (lhs.lastActivity, rhs.lastActivity) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.index < rhs.index
            }
        }.map(\.item)
    }

    /// 按「置顶优先 + 最近更新时间倒序」排列的会话 id
    public var sortedRailIds: [String] {
        Self.sortConversations(
            railIds,
            isPinned: { isPinned($0) },
            lastActivity: { botId in bots.first { $0.id == botId }.flatMap(lastActivity(forBot:)) }
        )
    }

    /// 切换指定话题的置顶状态：先乐观更新所属 Bot，返回同步给 server 落盘的请求
    public func togglePin(_ conversationId: String) -> EngineRequest? {
        let botId = thread(id: conversationId)?.botId ?? conversationId
        guard let index = bots.firstIndex(where: { $0.id == botId }) else { return nil }
        return setPinned(conversationId, pinned: !bots[index].isPinned)
    }

    /// 直接设置指定话题（所属 Bot）的置顶状态：先乐观更新本地镜像，返回同步给 server 落盘的请求
    public func setPinned(_ conversationId: String, pinned: Bool) -> EngineRequest? {
        let botId = thread(id: conversationId)?.botId ?? conversationId
        guard let index = bots.firstIndex(where: { $0.id == botId }) else { return nil }
        guard bots[index].isPinned != pinned else { return nil }
        var nextBots = bots
        nextBots[index].isPinned = pinned
        bots = nextBots
        botsRevision &+= 1
        return .setConversationPinned(threadId: conversationId, pinned: pinned)
    }
}

extension EngineMirror {
    /// Bot 是否停下来等用户处理（任一话题授权 / 提问，或等待作答的卡片）
    public func isWaitingForUser(_ bot: Bot) -> Bool {
        status(of: bot).state == .blocked || !pendingBlockingSurfaces(for: bot).isEmpty
    }

    /// 指定话题是否停下来等用户处理
    public func isWaitingForUser(threadId: String) -> Bool {
        status(ofThread: threadId).state == .blocked || !pendingBlockingSurfaces(forThread: threadId).isEmpty
    }
}
