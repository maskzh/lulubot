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
        self.enabled = enabled
        self.createdAt = createdAt
        self.lastFiredAt = lastFiredAt
        self.nextFireAt = nextFireAt
        self.lastStatus = lastStatus
        self.fireCount = fireCount
        self.maxRuns = maxRuns
    }

    /// 容错解码：后续新增字段时保证旧记录可读
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = try c.decode(String.self, forKey: .botId)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(ScheduleKind.self, forKey: .kind)
        prompt = try c.decode(String.self, forKey: .prompt)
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

    /// 原生定时任务主动推送的标准来源前缀（界面渲染时按当前语言本地化为「定时任务」/「Scheduled Task」）
    public static let proactiveLabelPrefix = "定时任务"

    /// 生成投递给 Bot 会话的定时任务触发消息
    public static func formatTriggerMessage(for schedule: BotSchedule) -> String {
        """
        [lulubot-schedule id=\(schedule.id) name=\(schedule.name)]
        \(schedule.prompt)

        （说明：这是 LuluBot 定时任务触发，无须调用 reply；如需向用户汇报，请调用 post 并传入 label: "\(proactiveLabelPrefix) · \(schedule.name)"，不传 task_id；若无新内容需要汇报，保持静默即可。）
        """
    }
}
