import Foundation

public enum SubagentElapsed: Codable, Equatable, Sendable {
    case working(since: Date)
    case stopped(seconds: Int)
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
