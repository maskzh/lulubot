import Foundation
import LuluBotCore
import LuluBotIM

/// 需要提醒用户的事件种类（由客户端决定是否、如何展示）
public enum BotNotificationKind: Equatable, Sendable {
    case reply(summary: String)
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
    public var groups: [BotGroup]
    public var railOrder: [String]
    public var tasks: [DispatchTask]
    public var surfaces: [BotSurface]
    public var schedules: [BotSchedule]
    public var botStatuses: [String: BotRuntimeStatus]
    public var sessionTitles: [String: String]
    public var botActivities: [String: BotActivity]
    public var subagentsByBot: [String: [SubagentTerminalInfo]]
    public var scheduleSessionStatuses: [String: BotRuntimeStatus]
    public var imStatuses: [IMChannelKey: IMConnectionState]
    public var featureSettings: FeatureSettings
    public var sharedSkills: [String]
}

/// 引擎推给客户端的增量事件：状态切片整体替换，其余为一次性动作
public enum EngineEvent: Sendable {
    case bots([Bot])
    case agents([ExternalAgent])
    case groups([BotGroup])
    case railOrder([String])
    case tasks([DispatchTask])
    /// 只追加了过程步骤的任务（免整表替换）
    case taskSteps(DispatchTask)
    case surfaces([BotSurface])
    case schedules([BotSchedule])
    case botStatuses([String: BotRuntimeStatus])
    case sessionTitles([String: String])
    case botActivities([String: BotActivity])
    case subagents([String: [SubagentTerminalInfo]])
    case scheduleSessionStatuses([String: BotRuntimeStatus])
    case imStatuses([IMChannelKey: IMConnectionState])
    case featureSettings(FeatureSettings)
    case sharedSkills([String])
    case notify(BotNotificationKind, botId: String, conversationId: String?)
    case clearNotifications(botId: String)
    /// 轻量提示（操作失败、已触发等）
    case toast(String)
}
