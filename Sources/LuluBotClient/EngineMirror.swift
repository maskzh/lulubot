import Foundation
import LuluBotCore
import LuluBotKit
import Observation

/// 引擎状态镜像：只由 server 推来的快照与事件写入，Mac 与 iOS 共用；平台副作用（预编译、通知等）由持有方在事件写入后处理
@MainActor
@Observable
public final class EngineMirror {
    /// 每个会话保留的最近消息条数（与 server 推送窗口一致）
    public static let visibleHistoryLimit = EngineProtocol.historyLimitPerConversation

    public private(set) var bots: [Bot] = []
    public private(set) var agents: [ExternalAgent] = []
    /// server 探测到已安装的 Agent id；旧版 server 不报时为 nil
    public private(set) var installedAgentIds: Set<String>?
    public private(set) var groups: [BotGroup] = []
    /// 全部任务（新的在前）
    public private(set) var tasks: [DispatchTask] = []
    /// Bot 通过 render 创建的 A2UI 交互卡片
    public private(set) var surfaces: [BotSurface] = []
    public private(set) var schedules: [BotSchedule] = []
    /// herdr 上报的各 Bot 会话状态
    public private(set) var botStatuses: [String: BotRuntimeStatus] = [:]
    public private(set) var sessionTitles: [String: String] = [:]
    /// 钩子上报的各 Bot 主会话当前模型名
    public private(set) var botModels: [String: String] = [:]
    /// 服务端探测到的各外部 Agent 可选模型目录
    public private(set) var agentModels: [String: [AgentModelOption]] = [:]
    /// 各 Bot 当前上下文与配额用量
    public private(set) var botUsages: [String: BotUsage] = [:]
    /// 钩子上报的各 Bot 实时过程活动
    public private(set) var botActivities: [String: BotActivity] = [:]
    /// 各 Bot 运行中的子 Agent 终端
    public private(set) var subagentsByBot: [String: [SubagentTerminalInfo]] = [:]
    /// 各 Bot 定时任务独立后台会话的运行态
    public private(set) var scheduleSessionStatuses: [String: BotRuntimeStatus] = [:]
    public private(set) var imStatuses: [IMChannelKey: IMConnectionState] = [:]
    public private(set) var serverSettings = ServerSettings()
    public private(set) var sharedSkills: [String] = []
    /// 各会话已读游标（旧版 server 未上报时为 nil）
    public private(set) var readCursors: [String: Date]?
    /// server 所在机器是否已安装 Rex（旧版 server 未上报时为 nil）
    public private(set) var isRexInstalled: Bool?
    /// 语音识别是否可用（旧版 server 未上报时为 nil，按不可用处理）
    public private(set) var speechRecognitionAvailable: Bool?
    /// 服务端同步过来的生成内容列表（覆盖所有 kind，按更新时间倒序）
    public private(set) var generatedContents: [GeneratedContentMeta] = []

    /// 已拿到当前 server 的首份快照
    public internal(set) var hasLoadedSnapshot = false
    /// 按会话（单聊为 Bot id，群聊为群 id）索引的最近任务，旧的在前
    public private(set) var tasksByConversation: [String: [DispatchTask]] = [:]
    /// 按会话索引的未读消息数（仅在值真正变化时写入，避免无关刷新触发侧栏/列表重绘）
    public private(set) var unreadCountByConversation: [String: Int] = [:]
    /// 所有会话的未读总数（供 MenuBar 与 Dock / App 角标订阅）
    public private(set) var totalUnreadCount: Int = 0
    /// 按 Bot ID 索引的最早进行中任务创建时间（覆盖单聊与群聊成员任务；仅在值变化时更新，避免 `status(of:)` 订阅全局 `tasks`）
    public private(set) var earliestPendingByBot: [String: Date] = [:]
    /// `@` 菜单目录缓存键（仅用于命中校验，不触发额外订阅）
    private struct MentionCatalogCacheKey: Equatable {
        let targetId: String?
        let isGroup: Bool
        let preferences: ClientPreferences
        let skills: [String]
        let extraTools: [String]
        let bots: [Bot]
    }

    @ObservationIgnored private var mentionCatalogCache: (key: MentionCatalogCacheKey, items: [MentionItem])?

    /// 工具文案最短展示时长到期时递增，驱动思考态刷新回「思考中」
    public private(set) var activityDisplayTick = 0

    public init() {}

    /// 每个会话里用户最近发的一条消息 id（iOS 分享推荐据此向系统登记会话）
    public var latestUserMessageIds: [String: String] {
        tasksByConversation.compactMapValues { $0.last(where: \.isUserMessage)?.id }
    }

    /// 当前数据导出为快照（存本地缓存用，载入时与 server 快照走同一路径）
    public func snapshot() -> EngineSnapshot {
        EngineSnapshot(
            bots: bots, agents: agents, groups: groups, tasks: tasks,
            surfaces: surfaces, schedules: schedules, botStatuses: botStatuses,
            sessionTitles: sessionTitles, botActivities: botActivities,
            subagentsByBot: subagentsByBot, scheduleSessionStatuses: scheduleSessionStatuses,
            imStatuses: imStatuses, serverSettings: serverSettings, sharedSkills: sharedSkills,
            installedAgentIds: installedAgentIds.map { $0.sorted() },
            readCursors: readCursors,
            isRexInstalled: isRexInstalled,
            botModels: botModels,
            agentModels: agentModels,
            botUsages: botUsages,
            speechRecognitionAvailable: speechRecognitionAvailable,
            generatedContents: generatedContents
        )
    }

    /// 写入一个事件，返回镜像是否变化（通知、提示类事件不改镜像，返回 false）
    @discardableResult
    public func apply(_ event: EngineEvent) -> Bool {
        switch event {
        case .bots(let next):
            guard bots != next else { return false }
            bots = next
            recomputeUnreadCounts()
        case .agents(let next):
            guard agents != next else { return false }
            agents = next
        case .installedAgents(let next):
            guard installedAgentIds != Set(next) else { return false }
            installedAgentIds = Set(next)
        case .groups(let next):
            guard groups != next else { return false }
            groups = next
            recomputeUnreadCounts()
        case .tasks(let next):
            guard tasks != next else { return false }
            tasks = next
            tasksByConversation = Self.index(next)
            updateEarliestPendingByBot(from: next)
            recomputeUnreadCounts()
        case .tasksChanged(let delta):
            let next = delta.applied(to: tasks)
            guard tasks != next else { return false }
            tasks = next
            tasksByConversation = Self.index(next)
            updateEarliestPendingByBot(from: next)
            recomputeUnreadCounts()
        case .taskSteps(let updated):
            guard tasks.mergeSteps(from: updated) else { return false }
            tasksByConversation[updated.conversationId]?.mergeSteps(from: updated)
        case .surfaces(let next):
            guard surfaces != next else { return false }
            surfaces = next
            recomputeUnreadCounts()
        case .schedules(let next):
            guard schedules != next else { return false }
            schedules = next
        case .botStatuses(let next):
            guard botStatuses != next else { return false }
            botStatuses = next
        case .sessionTitles(let next):
            guard sessionTitles != next else { return false }
            sessionTitles = next
        case .botActivities(let next):
            guard botActivities != next else { return false }
            applyActivities(next)
        case .subagents(let next):
            guard subagentsByBot != next else { return false }
            subagentsByBot = next
        case .scheduleSessionStatuses(let next):
            guard scheduleSessionStatuses != next else { return false }
            scheduleSessionStatuses = next
        case .imStatuses(let next):
            guard imStatuses != next else { return false }
            imStatuses = next
        case .serverSettings(let next):
            guard serverSettings != next else { return false }
            serverSettings = next
        case .sharedSkills(let next):
            guard sharedSkills != next else { return false }
            sharedSkills = next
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
        case .generatedContents(let next):
            guard generatedContents != next else { return false }
            generatedContents = next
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

    /// 会话的最近任务（旧的在前）
    public func tasks(for conversationId: String) -> [DispatchTask] {
        tasksByConversation[conversationId] ?? []
    }

    public func surfaces(for botId: String) -> [BotSurface] {
        surfaces.filter { $0.botId == botId }
    }

    public func surface(id: String) -> BotSurface? {
        surfaces.first { $0.id == id }
    }

    public func pendingBlockingSurfaces(for bot: Bot) -> [BotSurface] {
        surfaces.filter { $0.botId == bot.id && $0.mode == .blocking && $0.status == .active }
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

    public func subagents(for bot: Bot) -> [SubagentTerminalInfo] {
        subagentsByBot[bot.id] ?? []
    }

    public func agent(for bot: Bot) -> ExternalAgent? {
        agent(for: bot.agentId)
    }

    public func agent(for id: String) -> ExternalAgent? {
        agents.first { $0.id == id }
    }

    /// 群成员（按群里的顺序，已删除的 Bot 略过）
    public func members(of group: BotGroup) -> [Bot] {
        group.memberIds.compactMap { id in bots.first { $0.id == id } }
    }

    /// 群里正在处理的成员及其最早的进行中任务开始时间（按开始先后）
    public func busyMembers(of group: BotGroup) -> [(bot: Bot, startedAt: Date)] {
        let pending = tasks(for: group.id).filter { $0.isGroupMemberTask && $0.status.isPending }
        return members(of: group).compactMap { bot in
            pending.filter { $0.botId == bot.id }.map(\.createdAt).min().map { (bot, $0) }
        }
        .sorted { $0.startedAt < $1.startedAt }
    }

    public var activeTaskCount: Int {
        tasks.filter { $0.status.isPending }.count
    }

    /// 侧栏会话 id 的基础顺序：Bot 与群聊混排（展示排序见 `sortedRailIds`）
    public var railIds: [String] {
        bots.map(\.id) + groups.map(\.id)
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

    /// Bot 的展示状态：有进行中任务时立即显示为工作中，并补上钩子上报的实时动作
    public func status(of bot: Bot) -> BotRuntimeStatus {
        let reported = botStatuses[bot.id] ?? .offline
        let earliestPendingAt = earliestPendingByBot[bot.id]
        let hasPendingTasks = earliestPendingAt != nil
        let agent = agent(for: bot)
        var activity: BotActivity?
        if hasPendingTasks, reported.state != .offline, reported.state != .blocked,
           let fresh = freshActivity(for: bot.id, earliestPendingAt: earliestPendingAt) {
            _ = activityDisplayTick
            activity = fresh
        }
        return reported.resolving(
            hasPendingTasks: hasPendingTasks,
            agentIntegration: agent?.integration,
            agentName: agent?.name,
            activity: activity
        )
    }

    /// 聊天区底部思考态的起始时间：有进行中任务时取任务时间；若任务已 reply 结单但 Agent 仍在运行（working），继续展示思考态直至真正空闲
    public func thinkingStartDate(for bot: Bot, pendingStartDate: Date?) -> Date? {
        if let pendingStartDate { return pendingStartDate }
        let current = status(of: bot)
        guard current.state == .working else { return nil }
        return current.statusSince ?? Date.distantPast
    }

    /// 按 Bot ID 重算最早进行中任务时间；结果未变时不写入，避免无关任务变动触发侧栏与顶栏重绘
    private func updateEarliestPendingByBot(from list: [DispatchTask]) {
        var next: [String: Date] = [:]
        for task in list where task.status.isPending {
            if let existing = next[task.botId] {
                if task.createdAt < existing { next[task.botId] = task.createdAt }
            } else {
                next[task.botId] = task.createdAt
            }
        }
        if earliestPendingByBot != next {
            earliestPendingByBot = next
        }
    }

    /// 重算各会话的未读消息数与总数；值未变时不写入，维持细粒度 Observation 隔离
    private func recomputeUnreadCounts() {
        guard let cursors = readCursors else {
            if !unreadCountByConversation.isEmpty { unreadCountByConversation = [:] }
            if totalUnreadCount != 0 { totalUnreadCount = 0 }
            return
        }
        var nextByConversation: [String: Int] = [:]
        var total = 0
        for id in railIds {
            guard let cursor = cursors[id] else { continue }
            let count = UnreadCalculator.unreadCount(
                for: id,
                tasks: tasks(for: id),
                surfaces: surfaces(for: id),
                readCursor: cursor
            )
            if count > 0 {
                nextByConversation[id] = count
                total += count
            }
        }
        if unreadCountByConversation != nextByConversation {
            unreadCountByConversation = nextByConversation
        }
        if totalUnreadCount != total {
            totalUnreadCount = total
        }
    }

    // MARK: - 已读 / 未读查询与乐观更新

    /// 指定会话当前的未读条数
    public func unreadCount(for conversationId: String) -> Int {
        unreadCountByConversation[conversationId] ?? 0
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

    private func freshActivity(for botId: String, earliestPendingAt: Date?) -> BotActivity? {
        guard let activity = botActivities[botId] else { return nil }
        guard Date().timeIntervalSince(activity.updatedAt) <= BotActivityBridge.staleThresholdSeconds else { return nil }
        if let earliestPendingAt, activity.updatedAt < earliestPendingAt.addingTimeInterval(-1) {
            return nil
        }
        return activity
    }

    /// 刚结束的工具文案保留到最短展示时长后，再刷新回「思考中」
    private func applyActivities(_ next: [String: BotActivity]) {
        let previous = botActivities
        botActivities = next
        for (botId, latest) in next where previous[botId] != latest && latest.kind == .thinking && latest.previousKind != nil {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(BotActivityBridge.minimumToolDisplaySeconds))
                guard let self, self.botActivities[botId] == latest else { return }
                self.activityDisplayTick &+= 1
            }
        }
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
}

extension EngineSnapshot {
    /// 按事件拆开，与增量事件走同一写入路径
    public var events: [EngineEvent] {
        [
            .serverSettings(serverSettings), .agents(agents), .bots(bots), .groups(groups),
            .tasks(tasks), .surfaces(surfaces), .schedules(schedules), .botStatuses(botStatuses),
            .sessionTitles(sessionTitles), .botActivities(botActivities), .subagents(subagentsByBot),
            .scheduleSessionStatuses(scheduleSessionStatuses), .imStatuses(imStatuses), .sharedSkills(sharedSkills)
        ] + (installedAgentIds.map { [.installedAgents($0)] } ?? [])
            + (readCursors.map { [.readCursors($0)] } ?? [])
            + (isRexInstalled.map { [.rexInstalled($0)] } ?? [])
            + (speechRecognitionAvailable.map { [.speechRecognitionAvailable($0)] } ?? [])
            + (generatedContents.map { [.generatedContents($0)] } ?? [])
            + (botModels.map { [.botModels($0)] } ?? [])
            + (agentModels.map { [.agentModels($0)] } ?? [])
            + (botUsages.map { [.botUsages($0)] } ?? [])
    }
}

/// 对话对象：单个 Bot 或群聊。群聊与单聊共用同一套对话面板、对话流、输入框与独立窗口，
/// 会话 id（草稿、上下文、对话模型、窗口的键）单聊是 Bot id，群聊是群 id
public enum ChatTarget: Equatable, Identifiable, Sendable {
    case bot(Bot)
    case group(BotGroup)

    public var id: String {
        switch self {
        case .bot(let bot): return bot.id
        case .group(let group): return group.id
        }
    }

    public var name: String {
        switch self {
        case .bot(let bot): return bot.name
        case .group(let group): return group.name
        }
    }

    public var bot: Bot? {
        if case .bot(let bot) = self { return bot }
        return nil
    }

    public var group: BotGroup? {
        if case .group(let group) = self { return group }
        return nil
    }
}

extension EngineMirror {
    /// 按会话 id 找对话对象（Bot 或群）
    public func target(for id: String) -> ChatTarget? {
        if let bot = bots.first(where: { $0.id == id }) { return .bot(bot) }
        return groups.first { $0.id == id }.map(ChatTarget.group)
    }

    /// 会话里的 Bot：单聊就是它自己，群聊是群成员
    public func members(of target: ChatTarget) -> [Bot] {
        switch target {
        case .bot(let bot): [bot]
        case .group(let group): members(of: group)
        }
    }
}

extension EngineMirror {
    /// 已开启协作能力、可参与跨 Bot 协作与群聊的 Bot
    public var collaborativeBots: [Bot] {
        bots.filter { $0.isToolGroupEnabled(.collaboration) }
    }

    /// 输入框 @ 菜单目录（Mac 与 iOS 共用）：
    /// - 群聊：保留全部 Bot，未开启协作的 Bot 标记为禁用态；
    /// - 单聊：列其他全部 Bot、能力与技能；当前 Bot 未开启协作时其余 Bot 均标记为禁用态，否则未开启协作的目标 Bot 标记为禁用态；
    ///   能力项在设置里关掉或当前 Bot 关了对应工具组（苹果服务、记忆）时不列出
    /// - Parameter botSkills: 该 Bot 专属技能（Mac 本机扫描），缺省用共享技能
    public func mentionCatalog(for target: ChatTarget?, botSkills: [String]? = nil, preferences: ClientPreferences = ClientPreferences()) -> [MentionItem] {
        let isGroup: Bool
        if case .group = target { isGroup = true } else { isGroup = false }
        let resolvedSkills = isGroup ? [] : (botSkills ?? sharedSkills)
        let extraTools = isGroup ? [] : (target?.bot?.enabledMCPs ?? [])
        let cacheKey = MentionCatalogCacheKey(
            targetId: target?.id,
            isGroup: isGroup,
            preferences: preferences,
            skills: resolvedSkills,
            extraTools: extraTools,
            bots: bots
        )
        if let cached = mentionCatalogCache, cached.key == cacheKey {
            return cached.items
        }

        let targetDisabledReason = L("未开启协作", "Collaboration disabled")
        let built: [MentionItem]
        if isGroup {
            let candidates = bots.map { bot in
                MentionParser.BotCandidate(
                    name: bot.name,
                    summary: bot.summary,
                    disabledReason: bot.isToolGroupEnabled(.collaboration) ? nil : targetDisabledReason
                )
            }
            built = MentionParser.buildCatalog(preferences: preferences, skills: [], extraTools: [], botCandidates: candidates)
        } else {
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
                        name: candidate.name,
                        summary: candidate.summary,
                        disabledReason: reason
                    )
                }
            built = MentionParser.buildCatalog(
                preferences: preferences,
                skills: resolvedSkills,
                extraTools: extraTools,
                botCandidates: otherBots,
                disabledToolGroups: bot?.disabledToolGroups ?? []
            )
        }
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
    /// 该 Bot 的全部定时任务
    public func schedules(for bot: Bot) -> [BotSchedule] {
        schedules.filter { $0.botId == bot.id }
    }

    /// 独立定时任务后台会话在线时的运行态（会话未启动或已回收时为 nil）
    public func onlineScheduleSessionStatus(for schedule: BotSchedule) -> BotRuntimeStatus? {
        scheduleSessionStatuses[schedule.id].flatMap { $0.state == .offline ? nil : $0 }
    }

    /// 解析指定定时任务当前应展示在行尾的运行态快照（独立任务看自己的会话，主会话任务按 `activeScheduleId` 匹配）
    public func activeRuntimeStatus(for schedule: BotSchedule, of bot: Bot) -> BotRuntimeStatus? {
        switch schedule.sessionMode {
        case .isolated:
            guard let status = scheduleSessionStatuses[schedule.id],
                  Self.isDisplayableScheduleStatus(status) else { return nil }
            return status
        case .main:
            guard let status = botStatuses[bot.id],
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

    /// 指定 Bot 当前已启用的定时任务数（驱动两端顶栏角标）
    public func enabledScheduleCount(for bot: Bot) -> Int {
        schedules.reduce(0) { count, item in
            count + (item.botId == bot.id && item.enabled ? 1 : 0)
        }
    }

    /// 该 Bot 各独立定时任务后台会话的运行态
    private func scheduleSessionStatusList(of bot: Bot) -> [BotRuntimeStatus] {
        schedules.compactMap { $0.botId == bot.id ? scheduleSessionStatuses[$0.id] : nil }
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
        let hasFailedSchedule = schedules.contains { item in
            guard item.botId == bot.id else { return false }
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
        let failedCount = schedules.reduce(0) { count, item in
            guard item.botId == bot.id, case .failed = item.lastStatus else { return count }
            return count + 1
        }
        if failedCount > 0 {
            parts.append(L("\(failedCount) 个定时任务触发失败", "\(failedCount) scheduled task(s) failed"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Bot 主会话当前是否处于忙态（存在未完成主会话任务，或运行态为工作中 / 待处理）
    public func isBotBusy(_ bot: Bot) -> Bool {
        if tasks.contains(where: { $0.botId == bot.id && $0.groupId == nil && $0.status.isPending }) {
            return true
        }
        let state = status(of: bot).state
        return state == .working || state == .blocked
    }

    /// 切换 Agent 会结束现有会话（已有对话或会话在线），需先让用户确认
    public func switchingAgentEndsConversation(_ bot: Bot) -> Bool {
        bot.hasConversation || status(of: bot).state != .offline
    }

    /// 当前话题已有对话或会话在线时才允许开启新话题，避免空话题重复重置
    public func canStartNewTopic(_ bot: Bot) -> Bool {
        bot.hasConversation || status(of: bot).state != .offline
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
    /// 会话是否已置顶
    public func isPinned(_ conversationId: String) -> Bool {
        if let bot = bots.first(where: { $0.id == conversationId }) { return bot.isPinned }
        if let group = groups.first(where: { $0.id == conversationId }) { return group.isPinned }
        return false
    }

    /// 会话最近一次动静时间（最后一条任务的回复时间，未回复时取发出时间）
    public func lastActivity(for conversationId: String) -> Date? {
        tasks(for: conversationId).last.map { $0.reply?.createdAt ?? $0.createdAt }
    }

    /// 跨端统一的会话排序规则（单服与多服混排共用）：置顶优先，组内按最近更新时间倒序，无消息或同时间保持原顺序
    public static func sortConversations<Item>(
        _ items: [Item],
        isPinned: (Item) -> Bool,
        lastActivity: (Item) -> Date?
    ) -> [Item] {
        items.enumerated().sorted { lhs, rhs in
            let lPinned = isPinned(lhs.element)
            let rPinned = isPinned(rhs.element)
            if lPinned != rPinned { return lPinned }
            switch (lastActivity(lhs.element), lastActivity(rhs.element)) {
            case let (l?, r?) where l != r:
                return l > r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.offset < rhs.offset
            }
        }.map(\.element)
    }

    /// 按「置顶优先 + 最近更新时间倒序」排列的会话 id
    public var sortedRailIds: [String] {
        Self.sortConversations(railIds, isPinned: { isPinned($0) }, lastActivity: { lastActivity(for: $0) })
    }

    /// 切换指定会话的置顶状态：先乐观更新本地镜像，返回同步给 server 落盘的请求
    public func togglePin(_ conversationId: String) -> EngineRequest? {
        var found = false
        var pinned = false
        var nextBots = bots
        if let index = nextBots.firstIndex(where: { $0.id == conversationId }) {
            pinned = !nextBots[index].isPinned
            nextBots[index].isPinned = pinned
            bots = nextBots
            found = true
        }
        var nextGroups = groups
        if let index = nextGroups.firstIndex(where: { $0.id == conversationId }) {
            pinned = !nextGroups[index].isPinned
            nextGroups[index].isPinned = pinned
            groups = nextGroups
            found = true
        }
        guard found else { return nil }
        return .setConversationPinned(id: conversationId, pinned: pinned)
    }

    /// 直接设置指定会话的置顶状态：先乐观更新本地镜像，返回同步给 server 落盘的请求
    public func setPinned(_ conversationId: String, pinned: Bool) -> EngineRequest? {
        if let index = bots.firstIndex(where: { $0.id == conversationId }) {
            guard bots[index].isPinned != pinned else { return nil }
            var nextBots = bots
            nextBots[index].isPinned = pinned
            bots = nextBots
            return .setConversationPinned(id: conversationId, pinned: pinned)
        }
        if let index = groups.firstIndex(where: { $0.id == conversationId }) {
            guard groups[index].isPinned != pinned else { return nil }
            var nextGroups = groups
            nextGroups[index].isPinned = pinned
            groups = nextGroups
            return .setConversationPinned(id: conversationId, pinned: pinned)
        }
        return nil
    }
}

extension EngineMirror {
    /// Bot 是否停下来等用户处理（授权 / 提问，或等待作答的卡片）
    public func isWaitingForUser(_ bot: Bot) -> Bool {
        status(of: bot).state == .blocked || !pendingBlockingSurfaces(for: bot).isEmpty
    }
}
