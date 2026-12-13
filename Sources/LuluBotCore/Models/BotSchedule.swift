import Foundation

/// 定时任务触发方式：标准 5 段 Cron 或一次性绝对时间
public enum ScheduleKind: Codable, Equatable, Sendable {
    case cron(expression: String)
    case once(fireAt: Date)

    private enum CodingKeys: String, CodingKey {
        case type
        case expression
        case fireAt
    }

    private enum KindType: String, Codable {
        case cron
        case once
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(KindType.self, forKey: .type)
        switch type {
        case .cron:
            self = .cron(expression: try c.decode(String.self, forKey: .expression))
        case .once:
            self = .once(fireAt: try c.decode(Date.self, forKey: .fireAt))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .cron(let expression):
            try c.encode(KindType.cron, forKey: .type)
            try c.encode(expression, forKey: .expression)
        case .once(let fireAt):
            try c.encode(KindType.once, forKey: .type)
            try c.encode(fireAt, forKey: .fireAt)
        }
    }
}

/// 定时任务最近一次触发结果
public enum ScheduleRunStatus: Codable, Equatable, Sendable {
    case triggered
    case failed(message: String)

    private enum CodingKeys: String, CodingKey {
        case type
        case message
    }

    private enum StatusType: String, Codable {
        case triggered
        case failed
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(StatusType.self, forKey: .type)
        switch type {
        case .triggered:
            self = .triggered
        case .failed:
            self = .failed(message: try c.decode(String.self, forKey: .message))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .triggered:
            try c.encode(StatusType.triggered, forKey: .type)
        case .failed(let message):
            try c.encode(StatusType.failed, forKey: .type)
            try c.encode(message, forKey: .message)
        }
    }
}

/// 定时任务执行会话模式：独立后台会话（默认用于周期任务，不干扰主会话）或主会话（默认用于一次性任务，可感知当前对话上下文）
public enum ScheduleSessionMode: String, Codable, CaseIterable, Equatable, Sendable {
    case isolated
    case main

    /// 按任务触发类型推导默认会话模式：周期任务默认独立后台会话，一次性任务默认主会话
    public static func defaultMode(for kind: ScheduleKind) -> ScheduleSessionMode {
        switch kind {
        case .cron: return .isolated
        case .once: return .main
        }
    }
}

/// 由 LuluBot 原生托管、跨 Agent 通用且重启持久化的 Bot 定时任务
public struct BotSchedule: Codable, Identifiable, Equatable, Sendable {
    /// 定时任务 ID 中 slug 段最大长度
    private static let maxIdSlugLength = 16
    /// 定时任务 ID 尾部随机十六进制字符数
    private static let idRandomHexLength = 4

    public let id: String
    public let botId: String
    public var name: String
    public var kind: ScheduleKind
    public var prompt: String
    public var sessionMode: ScheduleSessionMode
    public var enabled: Bool
    public var createdAt: Date
    public var lastFiredAt: Date?
    public var nextFireAt: Date?
    public var lastStatus: ScheduleRunStatus?
    public var fireCount: Int
    public var maxRuns: Int?

    public init(
        id: String,
        botId: String,
        name: String,
        kind: ScheduleKind,
        prompt: String,
        sessionMode: ScheduleSessionMode? = nil,
        enabled: Bool = true,
        createdAt: Date = Date(),
        lastFiredAt: Date? = nil,
        nextFireAt: Date? = nil,
        lastStatus: ScheduleRunStatus? = nil,
        fireCount: Int = 0,
        maxRuns: Int? = nil
    ) {
        self.id = id
        self.botId = botId
        self.name = name
        self.kind = kind
        self.prompt = prompt
        self.sessionMode = sessionMode ?? ScheduleSessionMode.defaultMode(for: kind)
        self.enabled = enabled
        self.createdAt = createdAt
        self.lastFiredAt = lastFiredAt
        self.nextFireAt = nextFireAt
        self.lastStatus = lastStatus
        self.fireCount = fireCount
        self.maxRuns = maxRuns
    }

    /// 容错解码：缺少 `sessionMode` 时按任务类型推导默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = try c.decode(String.self, forKey: .botId)
        name = try c.decode(String.self, forKey: .name)
        let decodedKind = try c.decode(ScheduleKind.self, forKey: .kind)
        kind = decodedKind
        prompt = try c.decode(String.self, forKey: .prompt)
        sessionMode = try c.decodeIfPresent(ScheduleSessionMode.self, forKey: .sessionMode)
            ?? ScheduleSessionMode.defaultMode(for: decodedKind)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        lastFiredAt = try c.decodeIfPresent(Date.self, forKey: .lastFiredAt)
        nextFireAt = try c.decodeIfPresent(Date.self, forKey: .nextFireAt)
        lastStatus = try c.decodeIfPresent(ScheduleRunStatus.self, forKey: .lastStatus)
        fireCount = try c.decodeIfPresent(Int.self, forKey: .fireCount) ?? 0
        maxRuns = try c.decodeIfPresent(Int.self, forKey: .maxRuns)
    }

    /// 生成可读的短定时任务 ID：`sched-<slug>-<4hex>`
    public static func makeId(name: String, randomSuffix: String? = nil) -> String {
        let rawSlug = name.luluBotSlug(fallback: "task")
        let slug = String(rawSlug.prefix(maxIdSlugLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeSlug = slug.isEmpty ? "task" : slug
        let suffix = randomSuffix ?? String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(idRandomHexLength))
        return "sched-\(safeSlug)-\(suffix)"
    }

    /// 当前时间是否已到期且处于启用状态
    public func isDue(at now: Date) -> Bool {
        guard enabled, let nextFireAt else { return false }
        return nextFireAt <= now
    }

    /// 定时触发前推进状态：记录本次触发、递增次数、重算下次触发时间；一次性或达到 maxRuns 后自动暂停
    public mutating func advanceOnFire(at now: Date, calendar: Calendar = .current) {
        lastFiredAt = now
        fireCount += 1
        lastStatus = .triggered

        if let maxRuns, fireCount >= maxRuns {
            enabled = false
            nextFireAt = nil
            return
        }

        switch kind {
        case .once:
            enabled = false
            nextFireAt = nil
        case .cron(let expression):
            if let parsed = try? CronExpression(expression),
               let next = parsed.nextFireDate(after: now, calendar: calendar) {
                nextFireAt = next
            } else {
                enabled = false
                nextFireAt = nil
            }
        }
    }

    /// 手动立即执行时仅更新最近触发记录与计数，不影响正常定时周期
    public mutating func recordManualRun(at now: Date) {
        lastFiredAt = now
        fireCount += 1
        lastStatus = .triggered
    }

    /// 上一轮执行尚未结束时跳过本次重叠周期：仅顺延下次触发时间，不累加执行次数
    public mutating func skipOverlappedTick(at now: Date, calendar: Calendar = .current) {
        guard enabled, case .cron(let expression) = kind else { return }
        if let parsed = try? CronExpression(expression),
           let next = parsed.nextFireDate(after: now, calendar: calendar) {
            nextFireAt = next
        }
    }

    /// 原生定时任务主动推送的标准来源前缀（界面渲染时按当前语言本地化为「定时任务」/「Scheduled Task」）
    public static let proactiveLabelPrefix = "定时任务"

    /// 生成投递给 Bot 会话的定时任务触发消息
    /// - Parameter includePrompt: 首次下发或规则变更时为 `true`（附完整 prompt）；同会话内后续触发为 `false`（仅一行短提醒）
    public static func formatTriggerMessage(for schedule: BotSchedule, includePrompt: Bool = true) -> String {
        BotMessageEnvelope.wrap(
            [("schedule", schedule.id), ("name", schedule.name)],
            body: includePrompt ? schedule.prompt : "按本会话此前收到的指令执行。"
        )
    }
}

/// 按 `(botId, sessionMode)` 独立记录各会话中已下发过的定时任务签名，用于同会话内首次下发完整 prompt、后续仅发短提醒
public struct SchedulePromptTracker: Sendable, Equatable {
    /// 用于判断定时任务定义是否发生变更的签名
    public struct Signature: Equatable, Hashable, Sendable {
        public let name: String
        public let prompt: String

        public init(schedule: BotSchedule) {
            self.name = schedule.name
            self.prompt = schedule.prompt
        }
    }

    /// 缓存分桶键：同一 Bot 的主会话与独立后台定时会话互不干扰
    public struct BucketKey: Hashable, Sendable {
        public let botId: String
        public let sessionMode: ScheduleSessionMode

        public init(botId: String, sessionMode: ScheduleSessionMode) {
            self.botId = botId
            self.sessionMode = sessionMode
        }
    }

    private struct SessionState: Equatable, Sendable {
        /// 绑定到该会话的唯一标识，变更时自动失效
        var sessionKey: String
        /// 会话重置/终端重启代数：避免异步投递完成后将旧记录写回已清空的缓存
        var generation: UInt64
        /// schedule.id -> 当前会话已成功下发的任务签名
        var delivered: [String: Signature]
    }

    private var statesByBucket: [BucketKey: SessionState] = [:]

    public init() {}

    /// 生成指定 Bot 与会话模式的唯一会话标识
    public static func sessionKey(for bot: Bot, mode: ScheduleSessionMode) -> String {
        switch mode {
        case .main:
            return "\(bot.agentId)::main::\(bot.effectiveSessionId)"
        case .isolated:
            return "\(bot.agentId)::isolated::\(bot.scheduleSession(hasConversation: false).effectiveSessionId)"
        }
    }

    /// 读取指定 Bot 对应会话模式的当前缓存代数（用于校验异步投递期间是否发生过会话重置）
    public func generation(for botId: String, sessionMode: ScheduleSessionMode) -> UInt64 {
        statesByBucket[BucketKey(botId: botId, sessionMode: sessionMode)]?.generation ?? 0
    }

    /// 判定本次触发是否需要下发完整 prompt；独立后台会话长期复用、上下文会被压缩且无法查 schedule_list，始终全量下发
    public func shouldSendFullPrompt(for schedule: BotSchedule, bot: Bot) -> Bool {
        if schedule.sessionMode == .isolated { return true }
        let bucket = BucketKey(botId: bot.id, sessionMode: schedule.sessionMode)
        let key = Self.sessionKey(for: bot, mode: schedule.sessionMode)
        guard let state = statesByBucket[bucket], state.sessionKey == key else {
            return true
        }
        return state.delivered[schedule.id] != Signature(schedule: schedule)
    }

    /// 生成本次应投递的触发消息（不直接写入缓存，需在投递成功后调用 `markDelivered`）
    public func triggerMessage(for schedule: BotSchedule, bot: Bot) -> String {
        BotSchedule.formatTriggerMessage(
            for: schedule,
            includePrompt: shouldSendFullPrompt(for: schedule, bot: bot)
        )
    }

    /// 投递成功后记录该任务已在对应会话下发；若期间发生过会话重置（generation 变化），忽略本次写入
    public mutating func markDelivered(
        for schedule: BotSchedule,
        bot: Bot,
        expectedGeneration: UInt64? = nil
    ) {
        let bucket = BucketKey(botId: bot.id, sessionMode: schedule.sessionMode)
        let key = Self.sessionKey(for: bot, mode: schedule.sessionMode)
        let currentGen = statesByBucket[bucket]?.generation ?? 0
        if let expectedGeneration, expectedGeneration != currentGen {
            return
        }
        var state = statesByBucket[bucket] ?? SessionState(sessionKey: key, generation: currentGen, delivered: [:])
        if state.sessionKey != key {
            state.sessionKey = key
            state.delivered.removeAll()
        }
        state.delivered[schedule.id] = Signature(schedule: schedule)
        statesByBucket[bucket] = state
    }

    /// 清空指定 Bot 的已下发缓存；`sessionMode` 为 `nil` 时同时清空主会话与独立后台会话
    public mutating func clear(botId: String, sessionMode: ScheduleSessionMode? = nil) {
        let modes = sessionMode.map { [$0] } ?? ScheduleSessionMode.allCases
        for mode in modes {
            let bucket = BucketKey(botId: botId, sessionMode: mode)
            let nextGen = (statesByBucket[bucket]?.generation ?? 0) &+ 1
            statesByBucket[bucket] = SessionState(sessionKey: "", generation: nextGen, delivered: [:])
        }
    }

    /// 移除单条定时任务在所有会话模式下的缓存记录（删除定时任务时调用）
    public mutating func remove(scheduleId: String, botId: String) {
        for mode in ScheduleSessionMode.allCases {
            statesByBucket[BucketKey(botId: botId, sessionMode: mode)]?.delivered.removeValue(forKey: scheduleId)
        }
    }

    /// 按最新 Bot 列表同步：已删除的 Bot 移除缓存，会话标识发生变化的对应模式自动失效
    public mutating func sync(bots: [Bot]) {
        let liveById = Dictionary(uniqueKeysWithValues: bots.map { ($0.id, $0) })
        for bucket in Array(statesByBucket.keys) {
            guard let bot = liveById[bucket.botId] else {
                statesByBucket.removeValue(forKey: bucket)
                continue
            }
            if let state = statesByBucket[bucket],
               !state.sessionKey.isEmpty,
               state.sessionKey != Self.sessionKey(for: bot, mode: bucket.sessionMode) {
                clear(botId: bucket.botId, sessionMode: bucket.sessionMode)
            }
        }
    }
}

/// 后台定时会话需要提醒用户的异常跃迁事件
public enum ScheduleSessionAlert: Equatable, Sendable {
    case blocked(BotBlockedPrompt?)
    case error(String)
}

/// 定时任务投递失败提醒去重与 `-sched` 后台会话异常跃迁判定
/// 仅对状态变化或新错误发出提醒，避免周期性失败造成通知刷屏
public struct ScheduleAlertTracker: Sendable {
    /// 已发送过失败通知的定时任务最近一次归一化错误信息（key 为 scheduleId）
    private var lastNotifiedFailureByScheduleId: [String: String] = [:]

    public init() {}

    /// 记录定时任务自动触发失败；同任务同错误返回 false（抑制重复提醒），首次失败或错误内容变化返回 true
    public mutating func recordDeliveryFailure(scheduleId: String, message: String) -> Bool {
        let normalized = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if lastNotifiedFailureByScheduleId[scheduleId] == normalized {
            return false
        }
        lastNotifiedFailureByScheduleId[scheduleId] = normalized
        return true
    }

    /// 定时任务投递成功（恢复正常）后清除失败去重记录，后续再次失败时重新提醒
    public mutating func recordDeliverySuccess(scheduleId: String) {
        lastNotifiedFailureByScheduleId.removeValue(forKey: scheduleId)
    }

    /// 删除定时任务时清理对应去重记录
    public mutating func remove(scheduleId: String) {
        lastNotifiedFailureByScheduleId.removeValue(forKey: scheduleId)
    }

    /// 判定 `-sched` 后台会话状态更新是否构成需要提醒用户的异常跃迁
    /// 仅在非 blocked -> blocked 或非 error -> error 时返回告警；正常 running/idle/working/offline 或持续停留在同一异常态不打扰
    public static func sessionAlertTransition(
        from previous: BotRuntimeStatus?,
        to current: BotRuntimeStatus
    ) -> ScheduleSessionAlert? {
        if previous?.state != .blocked && current.state == .blocked {
            return .blocked(current.blocked)
        }
        let previousError = normalizedErrorMessage(from: previous)
        let currentError = normalizedErrorMessage(from: current)
        if previousError == nil, let currentError {
            return .error(currentError)
        }
        return nil
    }

    /// 提取去除首尾空白后的非空错误信息
    public static func normalizedErrorMessage(from status: BotRuntimeStatus?) -> String? {
        guard let raw = status?.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }
}
