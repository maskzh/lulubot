import Foundation
import LuluBotCore

/// IM 渠道连接状态条目（Protocol v10 线格式数组元素，避免非字符串键字典编成键值交替数组）
public struct IMChannelStatusEntry: Codable, Equatable, Sendable {
    public var botId: String
    public var channelId: String
    public var status: IMConnectionState

    public init(botId: String, channelId: String, status: IMConnectionState) {
        self.botId = botId
        self.channelId = channelId
        self.status = status
    }
}

/// 需要提醒用户的事件种类（由客户端决定是否、如何展示）
public enum BotNotificationKind: Equatable, Sendable {
    case reply(summary: String)
    case proactivePost(label: String?, summary: String)
    case taskFailed(reason: String)
    case question(title: String)
    case blocked(prompt: BotBlockedPrompt?)
    case subagentBlocked(subagentName: String, message: String?)
    case scheduleFailed(scheduleId: String, scheduleName: String, reason: String)
    case scheduleSessionBlocked(prompt: BotBlockedPrompt?)
    case scheduleSessionError(message: String)
}

/// 引擎状态快照：客户端连上后先拿全量，再按 `EngineEvent` 增量更新
public struct EngineSnapshot: Sendable {
    public var bots: [Bot]
    public var agents: [ExternalAgent]
    /// 仅包含开放话题（按 Bot、默认话题优先、最近活跃排序）
    public var threads: [BotThread]
    /// 项目列表（快照整表）
    public var projects: [Project]
    /// 各项目看板派生摘要（projectId → 摘要）
    public var projectBoards: [String: ProjectBoardSummary]
    public var tasks: [DispatchTask]
    public var surfaces: [BotSurface]
    public var schedules: [BotSchedule]
    /// 各话题运行态（threadId → 状态）
    public var threadStatuses: [String: BotRuntimeStatus]
    public var sessionTitles: [String: String]
    /// 各话题实时过程活动（threadId → 活动）
    public var threadActivities: [String: BotActivity]
    /// 各父话题下子代理终端列表
    public var subagentsByThread: [String: [SubagentTerminalInfo]]
    public var imStatuses: [IMChannelKey: IMConnectionState]
    public var serverSettings: ServerSettings
    public var sharedSkills: [String]
    /// server 所在机器上已安装的 Agent id（旧版 server 没有）
    public var installedAgentIds: [String]?
    /// 各话题已读游标（threadId → lastReadAt；旧版 server 没有）
    public var readCursors: [String: Date]?
    /// server 所在机器是否已安装 Rex（旧版 server 没有）
    public var isRexInstalled: Bool?
    /// 各话题最近一次通过 Hook 上报的模型名（旧版 server 没有）
    public var botModels: [String: String]?
    /// 各外部 Agent 探测到的可选模型列表（旧版 server 没有）
    public var agentModels: [String: [AgentModelOption]]?
    /// 各话题当前上下文与配额用量（旧版 server 没有；键为 threadId）
    public var botUsages: [String: BotUsage]?
    /// server 所在机器的主目录：远程客户端据此展开回复里 ~ 开头的路径（旧版 server 没有）
    public var homeDirectory: String?
    /// 语音识别是否可用（DeepSeek API Key 已配置；旧版 server 没有）
    public var speechRecognitionAvailable: Bool?
    /// 服务端持久化的生成内容列表（旧版 server 没有）
    public var generatedContents: [GeneratedContentMeta]?

    public init(
        bots: [Bot], agents: [ExternalAgent], threads: [BotThread], tasks: [DispatchTask],
        surfaces: [BotSurface], schedules: [BotSchedule], threadStatuses: [String: BotRuntimeStatus],
        sessionTitles: [String: String], threadActivities: [String: BotActivity],
        subagentsByThread: [String: [SubagentTerminalInfo]],
        imStatuses: [IMChannelKey: IMConnectionState], serverSettings: ServerSettings, sharedSkills: [String],
        installedAgentIds: [String]? = nil,
        readCursors: [String: Date]? = nil,
        isRexInstalled: Bool? = nil,
        botModels: [String: String]? = nil,
        agentModels: [String: [AgentModelOption]]? = nil,
        botUsages: [String: BotUsage]? = nil,
        homeDirectory: String? = nil,
        speechRecognitionAvailable: Bool? = nil,
        generatedContents: [GeneratedContentMeta]? = nil,
        projects: [Project] = [],
        projectBoards: [String: ProjectBoardSummary] = [:]
    ) {
        self.bots = bots
        self.agents = agents
        self.threads = threads
        self.projects = projects
        self.projectBoards = projectBoards
        self.tasks = tasks
        self.surfaces = surfaces
        self.schedules = schedules
        self.threadStatuses = threadStatuses
        self.sessionTitles = sessionTitles
        self.threadActivities = threadActivities
        self.subagentsByThread = subagentsByThread
        self.imStatuses = imStatuses
        self.serverSettings = serverSettings
        self.sharedSkills = sharedSkills
        self.installedAgentIds = installedAgentIds
        self.readCursors = readCursors
        self.isRexInstalled = isRexInstalled
        self.botModels = botModels
        self.agentModels = agentModels
        self.homeDirectory = homeDirectory
        self.botUsages = botUsages
        self.speechRecognitionAvailable = speechRecognitionAvailable
        self.generatedContents = generatedContents
    }

    /// 快照是否包含当前版本客户端所需的全部可选能力字段；旧版缓存缺少任一字段时应放弃 delta resume 改拉全量快照
    public var hasCompleteCapabilityFields: Bool {
        installedAgentIds != nil && readCursors != nil && isRexInstalled != nil && botModels != nil && botUsages != nil && homeDirectory != nil && speechRecognitionAvailable != nil && generatedContents != nil
    }
}

/// 引擎推给客户端的增量事件：状态切片整体替换，其余为一次性动作
public enum EngineEvent: Sendable {
    case bots([Bot])
    case agents([ExternalAgent])
    /// server 所在机器上已安装的 Agent id（手机无法自己探测）
    case installedAgents([String])
    /// 话题新增 / 更新与关闭移除的增量事件
    case threads(ThreadDelta)
    /// 全量快照中的开放话题整表替换（快照回放本地使用，不走线协议）
    case threadsSnapshot([BotThread])
    /// 在线项目增量事件：按 ID 合并项目并更新看板摘要
    case projects([Project], projectBoards: [String: ProjectBoardSummary])
    /// 全量快照中的项目与看板摘要整表替换（快照回放本地使用，不走线协议）
    case projectsSnapshot([Project], projectBoards: [String: ProjectBoardSummary])
    case tasks([DispatchTask])
    /// 只带变化的任务（免整表推送，表达不了时 server 退回 `.tasks`）
    case tasksChanged(TaskDelta)
    /// 只追加了过程步骤的任务（免整表替换）
    case taskSteps(DispatchTask)
    case surfaces([BotSurface])
    case schedules([BotSchedule])
    /// 各话题运行态全量字典替换
    case threadStatuses([String: BotRuntimeStatus])
    case sessionTitles([String: String])
    /// 各话题实时过程活动全量字典替换
    case threadActivities([String: BotActivity])
    /// 各父话题下子代理终端列表替换
    case subagents([String: [SubagentTerminalInfo]])
    case imStatuses([IMChannelKey: IMConnectionState])
    case serverSettings(ServerSettings)
    case sharedSkills([String])
    /// 各话题已读游标全量同步
    case readCursors([String: Date])
    /// server 所在机器是否已安装 Rex（移动端据此决定是否展示 Rex 入口）
    case rexInstalled(Bool)
    /// 语音识别是否可用（DeepSeek API Key 已配置，客户端据此决定长按说话是否可用）
    case speechRecognitionAvailable(Bool)
    /// 服务端生成内容列表替换
    case generatedContents([GeneratedContentMeta])
    /// 各话题最近一次通过 Hook 上报的模型名
    case botModels([String: String])
    /// 各外部 Agent 可选模型目录（由服务端异步探测）
    case agentModels([String: [AgentModelOption]])
    /// 各话题当前上下文与配额用量
    case botUsages([String: BotUsage])
    case notify(BotNotificationKind, botId: String, conversationId: String?)
    case clearNotifications(botId: String)
    /// 轻量提示（操作失败、已触发等）；conversationId 为所属话题 ID，客户端只在打开的正是该话题时显示，nil 为全局提示。
    /// 新增字段可缺省：旧 server 发来的没有它，旧客户端忽略它，不升协议版本
    case toast(String, conversationId: String? = nil)
}

/// 话题列表的增量：更新的话题原位替换，关闭的话题按 id 移除
public struct ThreadDelta: Codable, Equatable, Sendable {
    public var upserted: [BotThread]
    public var removedIds: [String]

    public init(upserted: [BotThread], removedIds: [String]) {
        self.upserted = upserted
        self.removedIds = removedIds
    }

    public var isEmpty: Bool { upserted.isEmpty && removedIds.isEmpty }

    /// 合并到现有话题列表
    public func applied(to threads: [BotThread]) -> [BotThread] {
        let removed = Set(removedIds)
        var pending = Dictionary(upserted.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var kept = threads.compactMap { thread -> BotThread? in
            guard !removed.contains(thread.id) else { return nil }
            return pending.removeValue(forKey: thread.id) ?? thread
        }
        kept.append(contentsOf: upserted.filter { pending[$0.id] != nil })
        return kept
    }
}

/// 任务列表的增量：改动的任务原位替换，新任务按 server 顺序插在最前（server 新的在前），删掉的按 id 移除
public struct TaskDelta: Codable, Equatable, Sendable {
    public var upserted: [DispatchTask]
    public var removedIds: [String]

    public init(upserted: [DispatchTask], removedIds: [String]) {
        self.upserted = upserted
        self.removedIds = removedIds
    }

    public var isEmpty: Bool { upserted.isEmpty && removedIds.isEmpty }

    /// 从 old 变到 new 的增量；合并结果与 new 顺序不一致（如重排）时表达不了，返回 nil，由调用方推整份
    public static func between(_ old: [DispatchTask], _ new: [DispatchTask]) -> TaskDelta? {
        let oldById = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let newIds = Set(new.map(\.id))
        let delta = TaskDelta(
            upserted: new.filter { oldById[$0.id] != $0 },
            removedIds: old.map(\.id).filter { !newIds.contains($0) }
        )
        return delta.applied(to: old).map(\.id) == new.map(\.id) ? delta : nil
    }

    /// 合并到现有任务列表
    public func applied(to tasks: [DispatchTask]) -> [DispatchTask] {
        let removed = Set(removedIds)
        var pending = Dictionary(upserted.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let kept = tasks.compactMap { task -> DispatchTask? in
            guard !removed.contains(task.id) else { return nil }
            return pending.removeValue(forKey: task.id) ?? task
        }
        return upserted.filter { pending[$0.id] != nil } + kept
    }
}

extension Array where Element == DispatchTask {
    /// 每个会话只留最近 limit 条，保持原顺序（server 新的在前）；推给客户端的任务都走这个窗口
    public func recentPerConversation(limit: Int = EngineProtocol.historyLimitPerConversation) -> [DispatchTask] {
        var counts: [String: Int] = [:]
        return filter { task in
            counts[task.conversationId, default: 0] += 1
            return counts[task.conversationId]! <= limit
        }
    }
}
