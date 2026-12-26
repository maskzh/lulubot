import Foundation

/// 话题种类（Protocol v12）
public enum ThreadKind: String, Codable, Equatable, Sendable {
    /// 每个 Bot 唯一的默认话题（沿用 botId 作为话题 ID）
    case `default`
    /// 用户新建的话题
    case user
    /// Bot 协作派单新建的话题
    case dispatch
    /// 独立定时任务话题
    case schedule
}

/// 话题状态：关闭后立即回收终端
public enum ThreadStatus: String, Codable, Equatable, Sendable {
    case open
    case closed
}

/// 话题启动模式
public enum ThreadLaunchMode: String, Codable, Equatable, Sendable {
    /// 在托管运行目录中启动
    case hosted
    /// 在目标目录中直接启动
    case direct
}

/// 话题外部引擎会话绑定状态
public enum ThreadSessionState: String, Codable, Equatable, Sendable {
    case none
    case pending
    case bound
}

/// 话题执行意图状态
public enum ThreadRunState: String, Codable, Equatable, Sendable {
    case starting
    case running
    case stopping
}

/// 话题外部引擎会话绑定
public struct ThreadSession: Codable, Equatable, Sendable {
    /// 接入方式（claudeCode / codex / agy / pi，未绑定时可为空）
    public var integration: String
    /// 引擎侧真实会话 ID
    public var externalId: String
    public var state: ThreadSessionState

    public init(integration: String = "", externalId: String = "", state: ThreadSessionState = .none) {
        self.integration = integration
        self.externalId = externalId
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case integration, externalId, state
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        integration = try c.decodeIfPresent(String.self, forKey: .integration) ?? ""
        externalId = try c.decodeIfPresent(String.self, forKey: .externalId) ?? ""
        state = try c.decodeIfPresent(ThreadSessionState.self, forKey: .state) ?? .none
    }
}

/// 当前执行意图（先持久化再操作终端）
public struct ThreadRun: Codable, Equatable, Sendable {
    public var generation: Int
    public var terminalName: String
    public var state: ThreadRunState
    public var startedAt: Date

    public init(generation: Int, terminalName: String, state: ThreadRunState, startedAt: Date = Date()) {
        self.generation = generation
        self.terminalName = terminalName
        self.state = state
        self.startedAt = startedAt
    }

    private enum CodingKeys: String, CodingKey {
        case generation, terminalName, state, startedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        terminalName = try c.decodeIfPresent(String.self, forKey: .terminalName) ?? ""
        state = try c.decodeIfPresent(ThreadRunState.self, forKey: .state) ?? .starting
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt) ?? Date()
    }
}

/// 单个话题元数据（state/threads.json）
public struct Thread: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let botId: String
    public var title: String
    public var kind: ThreadKind
    public var status: ThreadStatus
    public var runDir: String
    public var targetDir: String?
    public var launchMode: ThreadLaunchMode
    public var agentId: String
    public var session: ThreadSession
    public var generation: Int
    public var run: ThreadRun?
    public var scheduleId: String?
    public var createdAt: Date
    public var updatedAt: Date
    public var lastActiveAt: Date

    public var isOpen: Bool { status == .open }
    public var isDefault: Bool { kind == .default || id == botId }
    /// 当前存活终端名（无运行终端时为 nil）
    public var terminalName: String? {
        guard let run, run.state != .stopping else { return nil }
        return run.terminalName.isEmpty ? nil : run.terminalName
    }

    public init(
        id: String,
        botId: String,
        title: String,
        kind: ThreadKind = .user,
        status: ThreadStatus = .open,
        runDir: String = "",
        targetDir: String? = nil,
        launchMode: ThreadLaunchMode = .hosted,
        agentId: String = "",
        session: ThreadSession = ThreadSession(),
        generation: Int = 0,
        run: ThreadRun? = nil,
        scheduleId: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        lastActiveAt: Date? = nil
    ) {
        self.id = id
        self.botId = botId
        self.title = title
        self.kind = kind
        self.status = status
        self.runDir = runDir
        self.targetDir = targetDir
        self.launchMode = launchMode
        self.agentId = agentId
        self.session = session
        self.generation = generation
        self.run = run
        self.scheduleId = scheduleId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.lastActiveAt = lastActiveAt ?? updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, botId, title, kind, status, runDir, targetDir, launchMode, agentId
        case session, generation, run, scheduleId, createdAt, updatedAt, lastActiveAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        botId = try c.decode(String.self, forKey: .botId)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        kind = try c.decodeIfPresent(ThreadKind.self, forKey: .kind) ?? .user
        status = try c.decodeIfPresent(ThreadStatus.self, forKey: .status) ?? .open
        runDir = try c.decodeIfPresent(String.self, forKey: .runDir) ?? ""
        targetDir = try c.decodeIfPresent(String.self, forKey: .targetDir)
        launchMode = try c.decodeIfPresent(ThreadLaunchMode.self, forKey: .launchMode) ?? .hosted
        agentId = try c.decodeIfPresent(String.self, forKey: .agentId) ?? ""
        session = try c.decodeIfPresent(ThreadSession.self, forKey: .session) ?? ThreadSession()
        generation = try c.decodeIfPresent(Int.self, forKey: .generation) ?? 0
        run = try c.decodeIfPresent(ThreadRun.self, forKey: .run)
        scheduleId = try c.decodeIfPresent(String.self, forKey: .scheduleId)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
        lastActiveAt = try c.decodeIfPresent(Date.self, forKey: .lastActiveAt) ?? updatedAt
    }
}
