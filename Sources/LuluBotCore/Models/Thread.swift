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

/// 话题当前运行终端（客户端只解码终端名）
public struct ThreadRun: Codable, Equatable, Sendable {
    public var terminalName: String

    public init(terminalName: String = "") {
        self.terminalName = terminalName
    }
}

/// 话题外部引擎会话绑定状态
public enum ThreadSessionState: String, Codable, Equatable, Sendable {
    /// 尚未绑定外部会话
    case none
    /// 等待引擎回写真实会话 ID
    case pending
    /// 已绑定外部会话 ID
    case bound
}

/// 话题外部引擎会话绑定（只解码界面判定需要的字段，旧数据缺失按未绑定）
public struct ThreadSession: Codable, Equatable, Sendable {
    /// 外部会话 ID（未绑定时为空串）
    public var externalId: String
    /// 会话绑定状态
    public var state: ThreadSessionState

    public init(externalId: String = "", state: ThreadSessionState = .none) {
        self.externalId = externalId
        self.state = state
    }

    private enum CodingKeys: String, CodingKey {
        case externalId, state
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        externalId = try container.decodeIfPresent(String.self, forKey: .externalId) ?? ""
        state = try container.decodeIfPresent(ThreadSessionState.self, forKey: .state) ?? .none
    }
}

/// 客户端话题镜像（只保留界面实际使用的字段，其余服务端字段解码时自动忽略）
public struct BotThread: Codable, Equatable, Sendable, Identifiable {
    /// 懒创建草稿话题的本地合成 ID 前缀（仅在客户端存在，发出首条消息后由真实话题替换）
    public static let draftIdPrefix = "draft-"
    public let id: String
    public let botId: String
    /// 话题所属项目 ID；为空表示不属于任何项目
    public var projectId: String?
    public var title: String
    public var kind: ThreadKind
    public var status: ThreadStatus
    public var lastActiveAt: Date
    public var targetDir: String?
    public var run: ThreadRun?
    /// 派单话题的发起 Bot（仅创建时写入，存量不回填；用于显示「发起方 → 成员」）
    public var dispatchedByBotId: String?
    /// 外部引擎会话绑定（清空上下文后重置为未绑定）
    public var session: ThreadSession

    public var isOpen: Bool { status == .open }
    /// 是否为尚未真正创建的懒创建草稿话题
    public var isDraft: Bool { id.hasPrefix(Self.draftIdPrefix) }
    public var isDefault: Bool { kind == .default || id == botId }
    /// 是否为系统后台话题（独立定时任务或非项目单聊的 Bot 间派单）：不进用户话题列表、不计入顶栏徽标与未读
    public var isSystemBackground: Bool {
        kind == .schedule || (kind == .dispatch && (projectId == nil || projectId == ""))
    }
    /// 当前存活终端名（无运行终端时为 nil）
    public var terminalName: String? {
        guard let run, !run.terminalName.isEmpty else { return nil }
        return run.terminalName
    }

    public init(
        id: String,
        botId: String,
        projectId: String? = nil,
        title: String,
        kind: ThreadKind = .user,
        status: ThreadStatus = .open,
        lastActiveAt: Date = Date(),
        targetDir: String? = nil,
        run: ThreadRun? = nil,
        dispatchedByBotId: String? = nil,
        session: ThreadSession = ThreadSession()
    ) {
        self.id = id
        self.botId = botId
        self.projectId = projectId
        self.title = title
        self.kind = kind
        self.status = status
        self.lastActiveAt = lastActiveAt
        self.targetDir = targetDir
        self.run = run
        self.dispatchedByBotId = dispatchedByBotId
        self.session = session
    }

    private enum CodingKeys: String, CodingKey {
        case id, botId, projectId, title, kind, status, lastActiveAt, targetDir, run, dispatchedByBotId, session
    }

    /// 新增字段一律可缺省解码：旧缓存与旧版 server 缺少 `session` 时按未绑定处理
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        botId = try container.decode(String.self, forKey: .botId)
        projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
        title = try container.decode(String.self, forKey: .title)
        kind = try container.decode(ThreadKind.self, forKey: .kind)
        status = try container.decode(ThreadStatus.self, forKey: .status)
        lastActiveAt = try container.decode(Date.self, forKey: .lastActiveAt)
        targetDir = try container.decodeIfPresent(String.self, forKey: .targetDir)
        run = try container.decodeIfPresent(ThreadRun.self, forKey: .run)
        dispatchedByBotId = try container.decodeIfPresent(String.self, forKey: .dispatchedByBotId)
        session = try container.decodeIfPresent(ThreadSession.self, forKey: .session) ?? ThreadSession()
    }
}
