import Foundation

/// 协调 macOS 通知点击与 `applicationShouldHandleReopen` 之间的竞态，避免跳转独立窗口时误弹主窗口
public struct ReopenNotificationCoordinator: Sendable {
    /// 收到无可见窗口的 reopen 后，等待系统通知回调到达的延迟窗口（秒）
    public static let defaultReopenDelay: TimeInterval = 0.15
    /// 通知点击处理后的冷却窗口（秒），期间收到的 reopen 直接忽略
    public static let defaultNotificationCooldown: TimeInterval = 0.5
    /// reopen 误弹出主窗口后，若独立窗口通知在此时间窗内到达，则自动收起主窗口（秒）
    public static let defaultMainWindowDismissWindow: TimeInterval = 0.5

    /// reopen 事件的处理决策
    public enum ReopenDecision: Equatable, Sendable {
        case ignore
        case deferMainWindow(token: UInt64, delay: TimeInterval)
    }

    /// 通知点击触发的副作用指令
    public struct NotificationClickEffect: Equatable, Sendable {
        public let cancelledPendingReopen: Bool
        public let shouldDismissMainWindow: Bool

        public init(cancelledPendingReopen: Bool, shouldDismissMainWindow: Bool) {
            self.cancelledPendingReopen = cancelledPendingReopen
            self.shouldDismissMainWindow = shouldDismissMainWindow
        }
    }

    public let reopenDelay: TimeInterval
    public let notificationCooldown: TimeInterval
    public let mainWindowDismissWindow: TimeInterval

    private var nextToken: UInt64 = 0
    private var pendingToken: UInt64?
    private var lastNotificationClickAt: Date?
    private var lastReopenPresentedMainAt: Date?

    public init(
        reopenDelay: TimeInterval = defaultReopenDelay,
        notificationCooldown: TimeInterval = defaultNotificationCooldown,
        mainWindowDismissWindow: TimeInterval = defaultMainWindowDismissWindow
    ) {
        self.reopenDelay = reopenDelay
        self.notificationCooldown = notificationCooldown
        self.mainWindowDismissWindow = mainWindowDismissWindow
    }

    public mutating func handleReopen(hasVisibleWindows: Bool, now: Date) -> ReopenDecision {
        guard !hasVisibleWindows, !isWithinNotificationCooldown(now) else {
            return .ignore
        }
        nextToken &+= 1
        pendingToken = nextToken
        return .deferMainWindow(token: nextToken, delay: reopenDelay)
    }

    public mutating func completeDeferredReopen(token: UInt64, hasVisibleWindows: Bool, now: Date) -> Bool {
        guard pendingToken == token else { return false }
        pendingToken = nil
        guard !hasVisibleWindows, !isWithinNotificationCooldown(now) else {
            return false
        }
        lastReopenPresentedMainAt = now
        return true
    }

    public mutating func handleNotificationClick(opensStandaloneWindow: Bool, now: Date) -> NotificationClickEffect {
        let cancelledPendingReopen = pendingToken != nil
        pendingToken = nil
        lastNotificationClickAt = now

        let shouldDismissMainWindow: Bool
        if opensStandaloneWindow,
           let presentedAt = lastReopenPresentedMainAt,
           let elapsed = nonNegativeInterval(from: presentedAt, to: now),
           elapsed < mainWindowDismissWindow {
            shouldDismissMainWindow = true
            lastReopenPresentedMainAt = nil
        } else {
            shouldDismissMainWindow = false
        }

        return NotificationClickEffect(
            cancelledPendingReopen: cancelledPendingReopen,
            shouldDismissMainWindow: shouldDismissMainWindow
        )
    }

    public mutating func cancelPendingReopen() {
        pendingToken = nil
    }

    private func isWithinNotificationCooldown(_ now: Date) -> Bool {
        guard let clickedAt = lastNotificationClickAt,
              let elapsed = nonNegativeInterval(from: clickedAt, to: now) else {
            return false
        }
        return elapsed < notificationCooldown
    }

    private func nonNegativeInterval(from start: Date, to end: Date) -> TimeInterval? {
        let elapsed = end.timeIntervalSince(start)
        return elapsed >= 0 ? elapsed : nil
    }
}
