import Foundation
import LuluBotCore
import LuluBotKit

// MARK: - herdr-core 事件流、会话状态与编码子 Agent 同步

extension BotEngine {
    func startFollowingEvents() {
        eventsProcess?.terminate()
        eventsProcess = runtime.followEvents(
            onEvent: { [weak self] name in
                Task { @MainActor in await self?.refreshBotStates(terminalName: name) }
            },
            onTitle: { [weak self] terminal, title in
                Task { @MainActor in
                    guard let self, let bot = self.bots.first(where: {
                        $0.herdrSessionName == terminal || self.botStatuses[$0.id]?.address == terminal
                    }), self.sessionTitles[bot.id] != title else { return }
                    self.sessionTitles[bot.id] = title
                }
            },
            onTermination: { [weak self] in
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1))
                    guard let self, !self.isStopped else { return }
                    self.startFollowingEvents()
                }
            }
        )
        // 代为确认启动信任提示结束后重新判定：确认失败仍阻塞的才提醒
        runtime.onAutoConfirmEnded = { [weak self] name in
            Task { @MainActor in await self?.refreshBotStates(terminalName: name) }
        }
        // 启动及重连时立即做一次全量恢复：从 herdr-core 拉取所有 Bot 与运行中子 Agent 状态
        Task { @MainActor [weak self] in
            await self?.refreshBotStates()
        }
    }

    /// 并发刷新 Bot 状态与各 Bot 下属编码子 Agent 状态，并据此判定进行中任务是否结束
    public func refreshBotStates(terminalName: String? = nil) async {
        let isSubagentName = terminalName.map { name in
            name.hasPrefix("sub-") || subagentsByBot.values.contains { $0.contains { $0.address == name } }
        } ?? false
        let matchedBots = terminalName.map { name in bots.filter { $0.herdrSessionName == name || botStatuses[$0.id]?.address == name } } ?? []
        let matchedScheduleBots = terminalName.map { name in
            bots.filter { Bot.scheduleSessionName(base: $0.herdrSessionName) == name || scheduleSessionStatuses[$0.id]?.address == name }
        } ?? []
        let isScheduleSessionName = terminalName != nil && !matchedScheduleBots.isEmpty
        let groupSessions = runningGroupSessions().filter { terminalName == nil || $0.session.herdrSessionName == terminalName }
        let isGroupSessionName = terminalName != nil && !groupSessions.isEmpty
        let shouldRefreshBots = !isSubagentName && !isGroupSessionName && !isScheduleSessionName
        let shouldRefreshSubagents = terminalName == nil || isSubagentName || (matchedBots.isEmpty && !isGroupSessionName && !isScheduleSessionName)
        let runtime = runtime
        // 定时任务独立后台会话状态独立追踪，不污染主会话状态点与标题；离线或重启时仅清 isolated 缓存
        let scheduleTargets: [Bot] = if isScheduleSessionName {
            matchedScheduleBots
        } else if terminalName == nil {
            hasLoadedInitialRuntimeStates
                ? bots.filter { bot in
                    scheduleSessionStatuses[bot.id] != nil
                        || schedules.contains { $0.botId == bot.id && $0.sessionMode == .isolated }
                }
                : bots
        } else {
            []
        }
        if !scheduleTargets.isEmpty {
            let shouldNotifyTransition = hasLoadedInitialRuntimeStates
            await withTaskGroup(of: (String, BotRuntimeStatus).self) { group in
                for bot in scheduleTargets {
                    let session = bot.scheduleSession(hasConversation: false)
                    group.addTask { (bot.id, await runtime.queryStatus(for: session)) }
                }
                for await (botId, snapshot) in group {
                    var status = snapshot
                    status.title = nil
                    let isActiveOrAlert = Self.hasActiveScheduleStatus(status)
                    let hasIsolated = schedules.contains { $0.botId == botId && $0.sessionMode == .isolated }
                    // 已无任何 isolated 定时任务但残留空闲 -sched 进程：自动回收，避免后台常驻与误报「已就绪」
                    if !hasIsolated, status.state == .idle, !isActiveOrAlert {
                        if !stoppingScheduleSessionBotIds.contains(botId),
                           let bot = bots.first(where: { $0.id == botId }) {
                            stopScheduleSession(of: bot)
                        }
                        continue
                    }
                    if !hasIsolated, status.state == .offline, scheduleSessionStatuses[botId] == nil {
                        continue
                    }
                    if isActiveOrAlert {
                        status.activeScheduleId = activeIsolatedScheduleIds[botId]
                    } else {
                        activeIsolatedScheduleIds.removeValue(forKey: botId)
                        status.activeScheduleId = nil
                    }
                    let previousStatus = scheduleSessionStatuses[botId]
                    let previousState = previousStatus?.state
                    if scheduleSessionStatuses[botId] != status {
                        scheduleSessionStatuses[botId] = status
                    }
                    let wentOffline = previousState != nil && previousState != .offline && status.state == .offline
                    let terminalReplaced = previousStatus?.address != nil && status.address != nil && previousStatus?.address != status.address
                    if wentOffline || terminalReplaced {
                        schedulePromptTracker.clear(botId: botId, sessionMode: .isolated)
                    }
                    if shouldNotifyTransition,
                       let alert = ScheduleAlertTracker.sessionAlertTransition(from: previousStatus, to: status),
                       let bot = bots.first(where: { $0.id == botId }) {
                        switch alert {
                        case .blocked(let prompt):
                            notify(.scheduleSessionBlocked(prompt: prompt), bot: bot)
                        case .error(let message):
                            notify(.scheduleSessionError(message: message), bot: bot)
                        }
                    }
                }
            }
        }
        // 群会话只用来判定群任务的结束，不影响 Bot 的状态点与过程
        await withTaskGroup(of: (String, String, BotRuntimeStatus).self) { group in
            for (session, groupId) in groupSessions {
                group.addTask { (session.id, groupId, await runtime.queryStatus(for: session)) }
            }
            for await (botId, groupId, status) in group {
                settlePendingTasks(botId: botId, groupId: groupId, status: status)
            }
        }
        if shouldRefreshBots {
            let targets = matchedBots.isEmpty ? bots : matchedBots
            let shouldNotifyTransition = hasLoadedInitialRuntimeStates
            await withTaskGroup(of: (String, BotRuntimeStatus).self) { group in
                for bot in targets {
                    group.addTask {
                        let status = await runtime.queryStatus(for: bot)
                        return (bot.id, status)
                    }
                }
                for await (botId, snapshot) in group {
                    var status = snapshot
                    if sessionTitles[botId] != status.title { sessionTitles[botId] = status.title }
                    status.title = nil
                    let hasPendingSingleTask = tasks.contains { $0.botId == botId && $0.groupId == nil && $0.status.isPending }
                    if hasPendingSingleTask || !Self.hasActiveScheduleStatus(status) {
                        activeMainScheduleIds.removeValue(forKey: botId)
                        status.activeScheduleId = nil
                    } else {
                        status.activeScheduleId = activeMainScheduleIds[botId]
                    }
                    let previousStatus = botStatuses[botId]
                    let previousState = previousStatus?.state
                    if botStatuses[botId] != status { botStatuses[botId] = status }
                    let wentOffline = previousState != nil && previousState != .offline && status.state == .offline
                    let terminalReplaced = previousStatus?.address != nil && status.address != nil && previousStatus?.address != status.address
                    if wentOffline || terminalReplaced {
                        schedulePromptTracker.clear(botId: botId, sessionMode: .main)
                    }
                    recordProcessStep(botId: botId)
                    settlePendingTasks(botId: botId, status: status)
                    if let bot = bots.first(where: { $0.id == botId }),
                       shouldAlertBlocked(terminal: bot.herdrSessionName, status: status),
                       shouldNotifyTransition {
                        notify(.blocked(prompt: status.blocked), bot: bot)
                    }
                }
            }
            if terminalName == nil || matchedBots.isEmpty {
                hasLoadedInitialRuntimeStates = true
            }
        }
        if shouldRefreshSubagents {
            await refreshSubagents()
        }
    }

    /// 有进行中任务的群会话
    private func runningGroupSessions() -> [(session: Bot, groupId: String)] {
        var sessions: [String: (session: Bot, groupId: String)] = [:]
        for task in tasks where task.status == .running && task.isGroupMemberTask {
            guard let groupId = task.groupId, let bot = bots.first(where: { $0.id == task.botId }) else { continue }
            let session = bot.groupSession(groupId: groupId, hasConversation: false)
            sessions[session.herdrSessionName] = (session, groupId)
        }
        return Array(sessions.values)
    }

    /// 查询每个 Bot 下属运行中的编码子 Agent（并补充详细 OSC 7501 状态文案与实时 cwd）
    public func refreshSubagents() async {
        guard !refreshingSubagents else {
            needsSubagentRefresh = true
            return
        }
        refreshingSubagents = true
        repeat {
            needsSubagentRefresh = false
            await loadSubagents()
        } while needsSubagentRefresh
        refreshingSubagents = false
    }

    private func loadSubagents() async {
        let currentBots = bots
        let runtime = runtime
        let previousSnapshots = Dictionary(
            uniqueKeysWithValues: subagentsByBot.values.joined().map { ($0.name, $0) }
        )
        let shouldNotifyTransition = hasLoadedInitialSubagents
        var nextMap: [String: [SubagentTerminalInfo]] = [:]
        await withTaskGroup(of: (String, [SubagentTerminalInfo]).self) { group in
            for bot in currentBots {
                group.addTask {
                    let listed = await runtime.listSubagents(
                        parentSessionName: bot.herdrSessionName,
                        includeFinished: false
                    )
                    guard !listed.isEmpty else { return (bot.id, []) }
                    var detailed: [SubagentTerminalInfo] = []
                    for item in listed {
                        var snapshot = await runtime.getSubagentInfo(name: item.name) ?? item
                        snapshot.status.title = nil
                        if snapshot.isLive {
                            snapshot.elapsed = snapshot.elapsed(after: previousSnapshots[item.name], observedAt: Date())
                            detailed.append(snapshot)
                        }
                    }
                    return (bot.id, detailed)
                }
            }
            for await (botId, items) in group {
                if !items.isEmpty {
                    nextMap[botId] = items.sorted { $0.name < $1.name }
                }
            }
        }
        if subagentsByBot != nextMap {
            subagentsByBot = nextMap
        }
        // 已结束的子 Agent 不再出现，清掉其提醒记录
        for name in previousSnapshots.keys where !nextMap.values.contains(where: { $0.contains { $0.name == name } }) {
            _ = shouldAlertBlocked(terminal: name, status: BotRuntimeStatus(state: .offline))
        }
        for (botId, items) in nextMap {
            guard let bot = bots.first(where: { $0.id == botId }) else { continue }
            for item in items where shouldAlertBlocked(terminal: item.name, status: item.status) {
                if shouldNotifyTransition {
                    notify(
                        .subagentBlocked(
                            subagentName: item.name,
                            message: item.status.blocked?.message ?? item.status.message
                        ),
                        bot: bot
                    )
                }
            }
        }
        hasLoadedInitialSubagents = true
    }

    /// 阻塞是否需要提醒用户；Agent 自己在等待的登录到期时再查一次，仍阻塞才提醒
    private func shouldAlertBlocked(terminal: String, status: BotRuntimeStatus) -> Bool {
        if let delay = BlockedAlertTracker.recheckDelay(for: status) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                await self?.refreshBotStates(terminalName: terminal)
            }
        }
        return blockedAlerts.shouldAlert(terminal: terminal, status: status, autoConfirming: runtime.isAutoConfirming(terminal))
    }

    public func stopSubagent(name: String) {
        let runtime = runtime
        Task.detached { [weak self] in
            runtime.stopTerminal(name: name)
            await self?.refreshSubagents()
        }
    }

    /// 回答 Bot 的提问
    public func answerBlocked(_ bot: Bot, text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try runtime.answer(bot: bot, text: trimmed)
            markConversationReadToLatest(bot.id)
            emit(.clearNotifications(botId: bot.id))
        } catch {
            toast(L("发送失败：\(error.localizedDescription)", "Send failed: \(error.localizedDescription)"), conversationId: bot.id)
        }
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }

    /// 批准（回车确认当前选项）或拒绝（Esc）
    public func respondToPermission(_ bot: Bot, allow: Bool) {
        try? runtime.pressKeys(bot: bot, keys: [allow ? "enter" : "esc"])
        markConversationReadToLatest(bot.id)
        emit(.clearNotifications(botId: bot.id))
        Task { await refreshBotStates(terminalName: bot.herdrSessionName) }
    }
}
