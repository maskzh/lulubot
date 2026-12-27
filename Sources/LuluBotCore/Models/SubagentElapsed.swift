import Foundation

public enum SubagentElapsed: Codable, Equatable, Sendable {
    case working(since: Date)
    case stopped(seconds: Int)

    private enum CodingKeys: String, CodingKey {
        case type
        case since
        case seconds
    }

    /// 计时态类型标识：工作中
    private static let workingType = "working"
    /// 计时态类型标识：已停止
    private static let stoppedType = "stopped"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        switch type {
        case Self.workingType:
            self = .working(since: try c.decode(Date.self, forKey: .since))
        case Self.stoppedType:
            self = .stopped(seconds: try c.decode(Int.self, forKey: .seconds))
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "未知的 SubagentElapsed 类型：\(type)")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .working(let since):
            try c.encode(Self.workingType, forKey: .type)
            try c.encode(since, forKey: .since)
        case .stopped(let seconds):
            try c.encode(Self.stoppedType, forKey: .type)
            try c.encode(seconds, forKey: .seconds)
        }
    }
}

extension SubagentTerminalInfo {
    /// 是否已执行过至少一轮（未跑过首轮的无报错 idle 属于启动中，不应显示为已完成）
    public var hasCompletedAnyTurn: Bool {
        (status.turn ?? turn ?? 0) > 0 || elapsed != nil
    }

    /// 处于无报错的空闲态且尚未跑过任何一轮（刚创建仍在启动中）
    public var isStartingIdle: Bool {
        status.state == .idle && status.errorMessage == nil && !hasCompletedAnyTurn
    }

    /// 头像右下角状态徽标展示态：启动中显示为处理中，带报错的 idle 显示为警示橙点
    public var badgeState: BotRuntimeState {
        if isStartingIdle { return .working }
        if status.state == .idle && status.errorMessage != nil { return .blocked }
        return status.state
    }

    /// 是否正在等待用户确认（存活且处于阻塞态）
    public var isWaitingForUser: Bool {
        isLive && status.state == .blocked
    }

    /// 是否处于工作态（存活且工作中 / 运行中 / 启动中）
    public var isWorking: Bool {
        isLive && (status.state == .working || status.state == .running || isStartingIdle)
    }

    /// 等待确认时的一句话说明（单行折叠阻塞消息，空时返回 nil）
    public var blockedDetailText: String? {
        guard isWaitingForUser else { return nil }
        for candidate in [status.blocked?.message, status.message] {
            guard let line = candidate.map(Self.singleLine), !line.isEmpty else { continue }
            return line
        }
        return nil
    }

    /// 工作时的一句话动态文案（单行折叠，仅工作态返回）
    public var workingActivityText: String? {
        guard isWorking else { return nil }
        if isStartingIdle { return L("启动中…", "Starting…") }
        let command = status.foregroundCommand.map(Self.singleLine).flatMap { $0.isEmpty ? nil : $0 }
        switch status.state {
        case .working:
            if let message = status.message.map(Self.singleLine), !message.isEmpty { return message }
            if let command { return L("运行 \(command)", "Running \(command)") }
            return L("思考中", "Thinking")
        case .running:
            if let command { return L("运行 \(command)", "Running \(command)") }
            return L("运行中", "Running")
        default:
            return nil
        }
    }

    /// 折叠换行与连续空白为单行文本
    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    public func elapsed(after previous: Self?, observedAt: Date) -> SubagentElapsed? {
        guard isLive else { return nil }
        let prior = previous.flatMap { snapshot -> Self? in
            if let before = snapshot.status.createdAt, let after = status.createdAt, before != after { return nil }
            if let before = snapshot.address, let after = address, before != after { return nil }
            return snapshot
        }
        let previousTurn = prior?.status.turn ?? prior?.turn
        let currentTurn = status.turn ?? turn
        let sameTurn = previousTurn == nil || currentTurn == nil || previousTurn == currentTurn
        let transition = status.statusSince ?? observedAt
        switch status.state {
        case .working:
            if sameTurn, case .working = prior?.elapsed { return prior?.elapsed }
            return .working(since: transition)
        case .blocked, .idle:
            switch prior?.elapsed {
            case .working(let since):
                if let previousTurn, let currentTurn, !sameTurn,
                   !(currentTurn > previousTurn && currentTurn - 1 == previousTurn) { return nil }
                return .stopped(seconds: max(0, Int(transition.timeIntervalSince(since))))
            case .stopped where sameTurn: return prior?.elapsed
            default: return nil
            }
        case .running, .offline: return nil
        }
    }
}
