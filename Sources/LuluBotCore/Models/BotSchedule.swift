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
    /// 独立会话默认跑满多少轮后换新会话（控制上下文膨胀）
    public static let defaultSessionRotateRuns = 30

    public let id: String
    public let botId: String
    /// 所属项目 ID（nil 表示 Bot 级定时任务）
    public var projectId: String?
    /// 关联话题 ID（主会话指向默认话题，独立会话指向 thread-<scheduleId> 话题）
    public var threadId: String?
    /// 主动 post 的投递目标话题 ID；为空时默认投递到所属 Bot 的默认话题
    public var deliveryThreadId: String?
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
    /// 独立会话跑满多少轮后换新会话；nil 时用 `defaultSessionRotateRuns`
    public var sessionRotateRuns: Int?
    /// 独立会话代数：每次换新会话递增，参与派生 Agent 会话 id
    public var sessionEpoch: Int
    /// 当前代会话已跑的轮数
    public var sessionRuns: Int

    public init(
        id: String,
        botId: String,
        projectId: String? = nil,
        threadId: String? = nil,
        deliveryThreadId: String? = nil,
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
        maxRuns: Int? = nil,
        sessionRotateRuns: Int? = nil,
        sessionEpoch: Int = 0,
        sessionRuns: Int = 0
    ) {
        self.id = id
        self.botId = botId
        self.projectId = projectId
        self.threadId = threadId
        self.deliveryThreadId = deliveryThreadId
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
        self.sessionRotateRuns = sessionRotateRuns
        self.sessionEpoch = sessionEpoch
        self.sessionRuns = sessionRuns
    }

    /// 容错解码：缺少 `sessionMode` 时按任务类型推导默认值
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = try c.decode(String.self, forKey: .botId)
        projectId = try c.decodeIfPresent(String.self, forKey: .projectId)
        threadId = try c.decodeIfPresent(String.self, forKey: .threadId)
        deliveryThreadId = try c.decodeIfPresent(String.self, forKey: .deliveryThreadId)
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
        sessionRotateRuns = try c.decodeIfPresent(Int.self, forKey: .sessionRotateRuns)
        sessionEpoch = try c.decodeIfPresent(Int.self, forKey: .sessionEpoch) ?? 0
        sessionRuns = try c.decodeIfPresent(Int.self, forKey: .sessionRuns) ?? 0
    }

    /// 生成可读的短定时任务 ID：`sched-<slug>-<4hex>`
    public static func makeId(name: String, randomSuffix: String? = nil) -> String {
        let rawSlug = name.luluBotSlug(fallback: "task")
        let slug = String(rawSlug.prefix(maxIdSlugLength)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let safeSlug = slug.isEmpty ? "task" : slug
        let suffix = randomSuffix ?? String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(idRandomHexLength))
        return "sched-\(safeSlug)-\(suffix)"
    }

    /// 实际生效的换会话轮数
    public var effectiveSessionRotateRuns: Int {
        sessionRotateRuns ?? Self.defaultSessionRotateRuns
    }

    /// 原生定时任务主动推送的标准来源前缀（界面渲染时按当前语言本地化为「定时任务」/「Scheduled Task」）
    public static let proactiveLabelPrefix = "定时任务"
}

/// 后台定时会话错误信息归一化辅助（客户端用于展示 `-sched` 异常提示）
public enum ScheduleAlertTracker {
    /// 提取去除首尾空白后的非空错误信息
    public static func normalizedErrorMessage(from status: BotRuntimeStatus?) -> String? {
        guard let raw = status?.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return raw
    }
}
