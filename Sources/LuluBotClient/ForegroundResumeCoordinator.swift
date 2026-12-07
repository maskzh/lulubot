import Foundation

/// iOS 前后台切换时的重连决策状态机（纯逻辑，供单元测试锁定）：
/// - 冷启动首帧 `.inactive -> .active` 不打断初始连接
/// - 同一次回前台周期内，若 `willEnterForeground` 已发起重连，随后的 `.inactive -> .active` 不再重复触发重连掐断在途握手
/// - 未进后台的失焦（如系统弹窗、通知中心）恢复时，若连接已健康就绪或有在途发送/上传，禁止强行重置转发口与重连
public struct ForegroundResumeCoordinator: Sendable {
    /// 非活跃态达到该时长且连接不健康时，回到活跃态才触发重连
    public static let inactiveReconnectThreshold: Duration = .seconds(2)

    /// 是否已完成首次冷启动激活
    private var hasBecomeActiveOnce = false
    /// 是否进入过后台（由 `.background` 置位）
    private var wasInBackground = false
    /// 本次回前台周期是否已由 `willEnterForeground` 发起过重连（由紧随其后的 `.active` 消费）
    private var resumedByWillEnterForeground = false
    /// 进入非活跃态的时刻
    private var inactiveSince: ContinuousClock.Instant?

    public init() {}

    /// 收到 `UIApplication.willEnterForegroundNotification`：返回是否应执行回前台重连
    public mutating func handleWillEnterForeground(
        isConnectionHealthy: Bool,
        hasInFlightSend: Bool
    ) -> Bool {
        guard hasBecomeActiveOnce else { return false }
        wasInBackground = false
        inactiveSince = nil
        resumedByWillEnterForeground = true
        // 有在途发送且连接健康时，不强行掐断
        if hasInFlightSend && isConnectionHealthy { return false }
        return true
    }

    /// 场景进入 `.background`
    public mutating func handleDidEnterBackground() {
        wasInBackground = true
        resumedByWillEnterForeground = false
        inactiveSince = nil
    }

    /// 场景进入 `.inactive`
    public mutating func handleDidBecomeInactive(at now: ContinuousClock.Instant = .now) {
        if inactiveSince == nil {
            inactiveSince = now
        }
    }

    /// 场景进入 `.active`：返回是否应执行回前台重连
    public mutating func handleDidBecomeActive(
        at now: ContinuousClock.Instant = .now,
        isConnectionHealthy: Bool,
        isDisconnected: Bool,
        hasInFlightSend: Bool
    ) -> Bool {
        defer {
            hasBecomeActiveOnce = true
            wasInBackground = false
            resumedByWillEnterForeground = false
            inactiveSince = nil
        }
        guard hasBecomeActiveOnce else { return false }
        if resumedByWillEnterForeground { return false }
        if hasInFlightSend { return false }
        if wasInBackground { return true }
        if isConnectionHealthy { return false }
        let inactiveExceeded = inactiveSince.map { now - $0 >= Self.inactiveReconnectThreshold } ?? false
        return isDisconnected || inactiveExceeded
    }
}
