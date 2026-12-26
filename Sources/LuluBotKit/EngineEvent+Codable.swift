import Foundation
import LuluBotCore

// MARK: - IM 渠道状态数组转换

extension IMChannelStatusEntry {
    /// 将内存字典转为按 `(botId, channelId)` 排序的线格式数组
    static func entries(from map: [IMChannelKey: IMConnectionState]) -> [IMChannelStatusEntry] {
        map.map { IMChannelStatusEntry(botId: $0.key.botId, channelId: $0.key.channelId, status: $0.value) }
            .sorted { lhs, rhs in
                lhs.botId != rhs.botId ? lhs.botId < rhs.botId : lhs.channelId < rhs.channelId
            }
    }

    /// 将线格式数组还原为内存字典
    static func dictionary(from entries: [IMChannelStatusEntry]) -> [IMChannelKey: IMConnectionState] {
        var result: [IMChannelKey: IMConnectionState] = [:]
        for entry in entries {
            result[IMChannelKey(botId: entry.botId, channelId: entry.channelId)] = entry.status
        }
        return result
    }
}

// MARK: - BotNotificationKind 带标签联合体

extension BotNotificationKind: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case label
        case summary
        case reason
        case title
        case prompt
        case subagentName
        case message
        case scheduleId
        case scheduleName
    }

    /// 通知类型标签：回复完成
    private static let replyKind = "reply"
    /// 通知类型标签：主动推送消息
    private static let proactivePostKind = "proactivePost"
    /// 通知类型标签：任务失败
    private static let taskFailedKind = "taskFailed"
    /// 通知类型标签：需要回答问题
    private static let questionKind = "question"
    /// 通知类型标签：主会话阻塞
    private static let blockedKind = "blocked"
    /// 通知类型标签：子代理阻塞
    private static let subagentBlockedKind = "subagentBlocked"
    /// 通知类型标签：定时任务失败
    private static let scheduleFailedKind = "scheduleFailed"
    /// 通知类型标签：定时独立会话阻塞
    private static let scheduleSessionBlockedKind = "scheduleSessionBlocked"
    /// 通知类型标签：定时独立会话出错
    private static let scheduleSessionErrorKind = "scheduleSessionError"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case Self.replyKind:
            self = .reply(summary: try c.decode(String.self, forKey: .summary))
        case Self.proactivePostKind:
            self = .proactivePost(
                label: try c.decodeIfPresent(String.self, forKey: .label),
                summary: try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
            )
        case Self.taskFailedKind:
            self = .taskFailed(reason: try c.decode(String.self, forKey: .reason))
        case Self.questionKind:
            self = .question(title: try c.decode(String.self, forKey: .title))
        case Self.blockedKind:
            self = .blocked(prompt: try c.decodeIfPresent(BotBlockedPrompt.self, forKey: .prompt))
        case Self.subagentBlockedKind:
            self = .subagentBlocked(
                subagentName: try c.decode(String.self, forKey: .subagentName),
                message: try c.decodeIfPresent(String.self, forKey: .message)
            )
        case Self.scheduleFailedKind:
            self = .scheduleFailed(
                scheduleId: try c.decode(String.self, forKey: .scheduleId),
                scheduleName: try c.decode(String.self, forKey: .scheduleName),
                reason: try c.decode(String.self, forKey: .reason)
            )
        case Self.scheduleSessionBlockedKind:
            self = .scheduleSessionBlocked(prompt: try c.decodeIfPresent(BotBlockedPrompt.self, forKey: .prompt))
        case Self.scheduleSessionErrorKind:
            self = .scheduleSessionError(message: try c.decode(String.self, forKey: .message))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "未知的通知类型：\(kind)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .reply(let summary):
            try c.encode(Self.replyKind, forKey: .kind)
            try c.encode(summary, forKey: .summary)
        case .proactivePost(let label, let summary):
            try c.encode(Self.proactivePostKind, forKey: .kind)
            try c.encodeIfPresent(label, forKey: .label)
            try c.encode(summary, forKey: .summary)
        case .taskFailed(let reason):
            try c.encode(Self.taskFailedKind, forKey: .kind)
            try c.encode(reason, forKey: .reason)
        case .question(let title):
            try c.encode(Self.questionKind, forKey: .kind)
            try c.encode(title, forKey: .title)
        case .blocked(let prompt):
            try c.encode(Self.blockedKind, forKey: .kind)
            try c.encodeIfPresent(prompt, forKey: .prompt)
        case .subagentBlocked(let subagentName, let message):
            try c.encode(Self.subagentBlockedKind, forKey: .kind)
            try c.encode(subagentName, forKey: .subagentName)
            try c.encodeIfPresent(message, forKey: .message)
        case .scheduleFailed(let scheduleId, let scheduleName, let reason):
            try c.encode(Self.scheduleFailedKind, forKey: .kind)
            try c.encode(scheduleId, forKey: .scheduleId)
            try c.encode(scheduleName, forKey: .scheduleName)
            try c.encode(reason, forKey: .reason)
        case .scheduleSessionBlocked(let prompt):
            try c.encode(Self.scheduleSessionBlockedKind, forKey: .kind)
            try c.encodeIfPresent(prompt, forKey: .prompt)
        case .scheduleSessionError(let message):
            try c.encode(Self.scheduleSessionErrorKind, forKey: .kind)
            try c.encode(message, forKey: .message)
        }
    }
}

// MARK: - EngineSnapshot 编解码（imStatuses 使用 IMChannelStatusEntry 数组）

extension EngineSnapshot: Codable {
    private enum CodingKeys: String, CodingKey {
        case bots
        case agents
        case threads
        case projects
        case projectBoards
        case tasks
        case surfaces
        case schedules
        case threadStatuses
        case sessionTitles
        case threadActivities
        case subagentsByThread
        case imStatuses
        case serverSettings
        case sharedSkills
        case installedAgentIds
        case readCursors
        case isRexInstalled
        case botModels
        case agentModels
        case botUsages
        case homeDirectory
        case speechRecognitionAvailable
        case generatedContents
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let imEntries = try c.decodeIfPresent([IMChannelStatusEntry].self, forKey: .imStatuses) ?? []
        self.init(
            bots: try c.decodeIfPresent([Bot].self, forKey: .bots) ?? [],
            agents: try c.decodeIfPresent([ExternalAgent].self, forKey: .agents) ?? [],
            threads: try c.decodeIfPresent([BotThread].self, forKey: .threads) ?? [],
            tasks: try c.decodeIfPresent([DispatchTask].self, forKey: .tasks) ?? [],
            surfaces: try c.decodeIfPresent([BotSurface].self, forKey: .surfaces) ?? [],
            schedules: try c.decodeIfPresent([BotSchedule].self, forKey: .schedules) ?? [],
            threadStatuses: try c.decodeIfPresent([String: BotRuntimeStatus].self, forKey: .threadStatuses) ?? [:],
            sessionTitles: try c.decodeIfPresent([String: String].self, forKey: .sessionTitles) ?? [:],
            threadActivities: try c.decodeIfPresent([String: BotActivity].self, forKey: .threadActivities) ?? [:],
            subagentsByThread: try c.decodeIfPresent([String: [SubagentTerminalInfo]].self, forKey: .subagentsByThread) ?? [:],
            imStatuses: IMChannelStatusEntry.dictionary(from: imEntries),
            serverSettings: try c.decodeIfPresent(ServerSettings.self, forKey: .serverSettings) ?? ServerSettings(),
            sharedSkills: try c.decodeIfPresent([String].self, forKey: .sharedSkills) ?? [],
            installedAgentIds: try c.decodeIfPresent([String].self, forKey: .installedAgentIds),
            readCursors: try c.decodeIfPresent([String: Date].self, forKey: .readCursors),
            isRexInstalled: try c.decodeIfPresent(Bool.self, forKey: .isRexInstalled),
            botModels: try c.decodeIfPresent([String: String].self, forKey: .botModels),
            agentModels: try c.decodeIfPresent([String: [AgentModelOption]].self, forKey: .agentModels),
            botUsages: try c.decodeIfPresent([String: BotUsage].self, forKey: .botUsages),
            homeDirectory: try c.decodeIfPresent(String.self, forKey: .homeDirectory),
            speechRecognitionAvailable: try c.decodeIfPresent(Bool.self, forKey: .speechRecognitionAvailable),
            generatedContents: try c.decodeIfPresent([GeneratedContentMeta].self, forKey: .generatedContents),
            projects: try c.decodeIfPresent([Project].self, forKey: .projects) ?? [],
            projectBoards: try c.decodeIfPresent([String: ProjectBoardSummary].self, forKey: .projectBoards) ?? [:]
        )
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bots, forKey: .bots)
        try c.encode(agents, forKey: .agents)
        try c.encode(threads, forKey: .threads)
        try c.encode(projects, forKey: .projects)
        try c.encode(projectBoards, forKey: .projectBoards)
        try c.encode(tasks, forKey: .tasks)
        try c.encode(surfaces, forKey: .surfaces)
        try c.encode(schedules, forKey: .schedules)
        try c.encode(threadStatuses, forKey: .threadStatuses)
        try c.encode(sessionTitles, forKey: .sessionTitles)
        try c.encode(threadActivities, forKey: .threadActivities)
        try c.encode(subagentsByThread, forKey: .subagentsByThread)
        try c.encode(IMChannelStatusEntry.entries(from: imStatuses), forKey: .imStatuses)
        try c.encode(serverSettings, forKey: .serverSettings)
        try c.encode(sharedSkills, forKey: .sharedSkills)
        try c.encodeIfPresent(installedAgentIds, forKey: .installedAgentIds)
        try c.encodeIfPresent(readCursors, forKey: .readCursors)
        try c.encodeIfPresent(isRexInstalled, forKey: .isRexInstalled)
        try c.encodeIfPresent(botModels, forKey: .botModels)
        try c.encodeIfPresent(agentModels, forKey: .agentModels)
        try c.encodeIfPresent(botUsages, forKey: .botUsages)
        try c.encodeIfPresent(homeDirectory, forKey: .homeDirectory)
        try c.encodeIfPresent(speechRecognitionAvailable, forKey: .speechRecognitionAvailable)
        try c.encodeIfPresent(generatedContents, forKey: .generatedContents)
    }
}

// MARK: - EngineEvent 扁平命名事件编解码

extension EngineEvent: Codable {
    private enum EnvelopeKey: String, CodingKey {
        case event
        case data
    }

    /// 全部已知事件名（与 Protocol v12 规范一一对应）
    enum EventName: String {
        case bots
        case agents
        case installedAgents
        case threads
        case projects
        case tasks
        case tasksChanged
        case taskSteps
        case surfaces
        case schedules
        case threadStatuses
        case sessionTitles
        case threadActivities
        case subagents
        case imStatuses
        case serverSettings
        case sharedSkills
        case readCursors
        case rexInstalled
        case speechRecognitionAvailable
        case generatedContents
        case botModels
        case agentModels
        case botUsages
        case notify
        case clearNotifications
        case toast
    }

    private enum DataKey: String, CodingKey {
        case bots
        case agents
        case agentIds
        case threads
        case projects
        case projectBoards
        case tasks
        case upserted
        case removedIds
        case task
        case surfaces
        case schedules
        case threadStatuses
        case sessionTitles
        case threadActivities
        case subagentsByThread
        case imStatuses
        case serverSettings
        case sharedSkills
        case readCursors
        case isRexInstalled
        case speechRecognitionAvailable
        case generatedContents
        case botModels
        case agentModels
        case botUsages
        case botId
        case conversationId
        case notification
        case message
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: EnvelopeKey.self)
        let rawName = try c.decode(String.self, forKey: .event)
        guard let decoded = try Self.decodePayload(name: rawName, from: c, dataKey: .data) else {
            throw DecodingError.dataCorruptedError(forKey: .event, in: c, debugDescription: "未知事件名：\(rawName)")
        }
        self = decoded
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: EnvelopeKey.self)
        try encodePayload(into: &c, eventKey: .event, dataKey: .data)
    }

    /// 将事件名与 `data` 对象写入调用方容器（供 `EngineEvent` 与 `ServerFrame.event` 共用）
    func encodePayload<K: CodingKey>(
        into container: inout KeyedEncodingContainer<K>,
        eventKey: K,
        dataKey: K
    ) throws {
        switch self {
        case .bots(let bots):
            try container.encode(EventName.bots.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(bots, forKey: .bots)
        case .agents(let agents):
            try container.encode(EventName.agents.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(agents, forKey: .agents)
        case .installedAgents(let agentIds):
            try container.encode(EventName.installedAgents.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(agentIds, forKey: .agentIds)
        case .threads(let delta):
            try container.encode(EventName.threads.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(delta.upserted, forKey: .upserted)
            try d.encode(delta.removedIds, forKey: .removedIds)
        case .threadsSnapshot(let threads):
            try container.encode(EventName.threads.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(threads, forKey: .upserted)
            try d.encode([String](), forKey: .removedIds)
        case .projects(let projects, let projectBoards):
            try container.encode(EventName.projects.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(projects, forKey: .projects)
            try d.encode(projectBoards, forKey: .projectBoards)
        case .projectsSnapshot(let projects, let projectBoards):
            try container.encode(EventName.projects.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(projects, forKey: .projects)
            try d.encode(projectBoards, forKey: .projectBoards)
        case .tasks(let tasks):
            try container.encode(EventName.tasks.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(tasks, forKey: .tasks)
        case .tasksChanged(let delta):
            try container.encode(EventName.tasksChanged.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(delta.upserted, forKey: .upserted)
            try d.encode(delta.removedIds, forKey: .removedIds)
        case .taskSteps(let task):
            try container.encode(EventName.taskSteps.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(task, forKey: .task)
        case .surfaces(let surfaces):
            try container.encode(EventName.surfaces.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(surfaces, forKey: .surfaces)
        case .schedules(let schedules):
            try container.encode(EventName.schedules.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(schedules, forKey: .schedules)
        case .threadStatuses(let statuses):
            try container.encode(EventName.threadStatuses.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(statuses, forKey: .threadStatuses)
        case .sessionTitles(let titles):
            try container.encode(EventName.sessionTitles.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(titles, forKey: .sessionTitles)
        case .threadActivities(let activities):
            try container.encode(EventName.threadActivities.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(activities, forKey: .threadActivities)
        case .subagents(let subagentsByThread):
            try container.encode(EventName.subagents.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(subagentsByThread, forKey: .subagentsByThread)
        case .imStatuses(let statuses):
            try container.encode(EventName.imStatuses.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(IMChannelStatusEntry.entries(from: statuses), forKey: .imStatuses)
        case .serverSettings(let settings):
            try container.encode(EventName.serverSettings.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(settings, forKey: .serverSettings)
        case .sharedSkills(let skills):
            try container.encode(EventName.sharedSkills.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(skills, forKey: .sharedSkills)
        case .readCursors(let cursors):
            try container.encode(EventName.readCursors.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(cursors, forKey: .readCursors)
        case .rexInstalled(let installed):
            try container.encode(EventName.rexInstalled.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(installed, forKey: .isRexInstalled)
        case .speechRecognitionAvailable(let available):
            try container.encode(EventName.speechRecognitionAvailable.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(available, forKey: .speechRecognitionAvailable)
        case .generatedContents(let list):
            try container.encode(EventName.generatedContents.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(list, forKey: .generatedContents)
        case .botModels(let models):
            try container.encode(EventName.botModels.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(models, forKey: .botModels)
        case .agentModels(let catalog):
            try container.encode(EventName.agentModels.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(catalog, forKey: .agentModels)
        case .botUsages(let usages):
            try container.encode(EventName.botUsages.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(usages, forKey: .botUsages)
        case .notify(let notification, let botId, let conversationId):
            try container.encode(EventName.notify.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(botId, forKey: .botId)
            try d.encodeIfPresent(conversationId, forKey: .conversationId)
            try d.encode(notification, forKey: .notification)
        case .clearNotifications(let botId):
            try container.encode(EventName.clearNotifications.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(botId, forKey: .botId)
        case .toast(let message, let conversationId):
            try container.encode(EventName.toast.rawValue, forKey: eventKey)
            var d = container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
            try d.encode(message, forKey: .message)
            try d.encodeIfPresent(conversationId, forKey: .conversationId)
        }
    }

    /// 按事件名解码 `data` 对象；遇到未知事件名返回 nil 以便上层静默忽略
    static func decodePayload<K: CodingKey>(
        name rawName: String,
        from container: KeyedDecodingContainer<K>,
        dataKey: K
    ) throws -> EngineEvent? {
        guard let name = EventName(rawValue: rawName) else { return nil }
        let d = try container.nestedContainer(keyedBy: DataKey.self, forKey: dataKey)
        switch name {
        case .bots:
            return .bots(try d.decode([Bot].self, forKey: .bots))
        case .agents:
            return .agents(try d.decode([ExternalAgent].self, forKey: .agents))
        case .installedAgents:
            return .installedAgents(try d.decode([String].self, forKey: .agentIds))
        case .threads:
            return .threads(ThreadDelta(
                upserted: try d.decodeIfPresent([BotThread].self, forKey: .upserted) ?? [],
                removedIds: try d.decodeIfPresent([String].self, forKey: .removedIds) ?? []
            ))
        case .projects:
            return .projects(
                try d.decodeIfPresent([Project].self, forKey: .projects) ?? [],
                projectBoards: try d.decodeIfPresent([String: ProjectBoardSummary].self, forKey: .projectBoards) ?? [:]
            )
        case .tasks:
            return .tasks(try d.decode([DispatchTask].self, forKey: .tasks))
        case .tasksChanged:
            return .tasksChanged(TaskDelta(
                upserted: try d.decodeIfPresent([DispatchTask].self, forKey: .upserted) ?? [],
                removedIds: try d.decodeIfPresent([String].self, forKey: .removedIds) ?? []
            ))
        case .taskSteps:
            return .taskSteps(try d.decode(DispatchTask.self, forKey: .task))
        case .surfaces:
            return .surfaces(try d.decode([BotSurface].self, forKey: .surfaces))
        case .schedules:
            return .schedules(try d.decode([BotSchedule].self, forKey: .schedules))
        case .threadStatuses:
            return .threadStatuses(try d.decode([String: BotRuntimeStatus].self, forKey: .threadStatuses))
        case .sessionTitles:
            return .sessionTitles(try d.decode([String: String].self, forKey: .sessionTitles))
        case .threadActivities:
            return .threadActivities(try d.decode([String: BotActivity].self, forKey: .threadActivities))
        case .subagents:
            return .subagents(try d.decode([String: [SubagentTerminalInfo]].self, forKey: .subagentsByThread))
        case .imStatuses:
            let entries = try d.decode([IMChannelStatusEntry].self, forKey: .imStatuses)
            return .imStatuses(IMChannelStatusEntry.dictionary(from: entries))
        case .serverSettings:
            return .serverSettings(try d.decode(ServerSettings.self, forKey: .serverSettings))
        case .sharedSkills:
            return .sharedSkills(try d.decode([String].self, forKey: .sharedSkills))
        case .readCursors:
            return .readCursors(try d.decode([String: Date].self, forKey: .readCursors))
        case .rexInstalled:
            return .rexInstalled(try d.decode(Bool.self, forKey: .isRexInstalled))
        case .speechRecognitionAvailable:
            return .speechRecognitionAvailable(try d.decode(Bool.self, forKey: .speechRecognitionAvailable))
        case .generatedContents:
            return .generatedContents(try d.decode([GeneratedContentMeta].self, forKey: .generatedContents))
        case .botModels:
            return .botModels(try d.decode([String: String].self, forKey: .botModels))
        case .agentModels:
            return .agentModels(try d.decode([String: [AgentModelOption]].self, forKey: .agentModels))
        case .botUsages:
            return .botUsages(try d.decode([String: BotUsage].self, forKey: .botUsages))
        case .notify:
            return .notify(
                try d.decode(BotNotificationKind.self, forKey: .notification),
                botId: try d.decode(String.self, forKey: .botId),
                conversationId: try d.decodeIfPresent(String.self, forKey: .conversationId)
            )
        case .clearNotifications:
            return .clearNotifications(botId: try d.decode(String.self, forKey: .botId))
        case .toast:
            return .toast(
                try d.decode(String.self, forKey: .message),
                conversationId: try d.decodeIfPresent(String.self, forKey: .conversationId)
            )
        }
    }
}
