import Foundation
import Testing
@testable import LuluBotCore

@Suite("通知点击与 Reopen 窗口协调")
struct ReopenNotificationCoordinatorTests {
    @Test("reopen 先触发、通知点击紧随其后：取消主窗口弹出，仅打开独立窗口")
    func reopenThenNotificationCancelsMainWindow() {
        var coordinator = ReopenNotificationCoordinator()
        let t0 = Date(timeIntervalSince1970: 1_000)

        let decision = coordinator.handleReopen(hasVisibleWindows: false, now: t0)
        guard case .deferMainWindow(let token, let delay) = decision else {
            Issue.record("预期延迟打开主窗口，实际为 \(decision)")
            return
        }
        #expect(delay == ReopenNotificationCoordinator.defaultReopenDelay)

        let effect = coordinator.handleNotificationClick(
            opensStandaloneWindow: true,
            now: t0.addingTimeInterval(0.03)
        )
        #expect(effect.cancelledPendingReopen)
        #expect(!effect.shouldDismissMainWindow)

        let shouldPresent = coordinator.completeDeferredReopen(
            token: token,
            hasVisibleWindows: false,
            now: t0.addingTimeInterval(delay)
        )
        #expect(!shouldPresent)
    }

    @Test("通知点击先触发、reopen 紧随其后：冷却期内忽略 reopen，不弹主窗口")
    func notificationThenReopenIsIgnoredWithinCooldown() {
        var coordinator = ReopenNotificationCoordinator()
        let t0 = Date(timeIntervalSince1970: 2_000)

        let effect = coordinator.handleNotificationClick(opensStandaloneWindow: true, now: t0)
        #expect(!effect.cancelledPendingReopen)
        #expect(!effect.shouldDismissMainWindow)

        let duringCooldown = coordinator.handleReopen(
            hasVisibleWindows: false,
            now: t0.addingTimeInterval(0.2)
        )
        #expect(duringCooldown == .ignore)

        // 冷却窗口过期后，正常点击程序坞应恢复触发延迟打开主窗口
        let afterCooldown = coordinator.handleReopen(
            hasVisibleWindows: false,
            now: t0.addingTimeInterval(ReopenNotificationCoordinator.defaultNotificationCooldown + 0.05)
        )
        guard case .deferMainWindow = afterCooldown else {
            Issue.record("预期冷却期结束后恢复延迟打开主窗口，实际为 \(afterCooldown)")
            return
        }
    }

    @Test("纯粹点击程序坞图标（无通知点击）：延迟窗口到期后正常打开主窗口")
    func pureDockReopenOpensMainWindowAfterDelay() {
        var coordinator = ReopenNotificationCoordinator()
        let t0 = Date(timeIntervalSince1970: 3_000)

        let decision = coordinator.handleReopen(hasVisibleWindows: false, now: t0)
        guard case .deferMainWindow(let token, let delay) = decision else {
            Issue.record("预期延迟打开主窗口，实际为 \(decision)")
            return
        }

        let shouldPresent = coordinator.completeDeferredReopen(
            token: token,
            hasVisibleWindows: false,
            now: t0.addingTimeInterval(delay)
        )
        #expect(shouldPresent)
    }

    @Test("reopen 刚误弹出主窗口后极短时间内到达独立窗口通知：指示收起主窗口；超时则不误关")
    func dismissesRecentlyReopenPresentedMainWindowOnlyWithinWindow() {
        var coordinator = ReopenNotificationCoordinator()
        let t0 = Date(timeIntervalSince1970: 4_000)

        guard case .deferMainWindow(let token1, let delay) = coordinator.handleReopen(hasVisibleWindows: false, now: t0) else {
            Issue.record("预期延迟打开主窗口")
            return
        }
        let presentedAt = t0.addingTimeInterval(delay)
        let presented1 = coordinator.completeDeferredReopen(token: token1, hasVisibleWindows: false, now: presentedAt)
        #expect(presented1)

        // 200ms 内到达独立窗口通知：应自动收起刚刚误弹出的主窗口
        let quickEffect = coordinator.handleNotificationClick(
            opensStandaloneWindow: true,
            now: presentedAt.addingTimeInterval(0.2)
        )
        #expect(!quickEffect.cancelledPendingReopen)
        #expect(quickEffect.shouldDismissMainWindow)

        // 再次 reopen 并弹出主窗口，超过 500ms 后才点击通知：不应误关用户手动保留的主窗口
        let t1 = presentedAt.addingTimeInterval(2.0)
        guard case .deferMainWindow(let token2, _) = coordinator.handleReopen(hasVisibleWindows: false, now: t1) else {
            Issue.record("预期第二次 reopen 延迟打开主窗口")
            return
        }
        let presentedAt2 = t1.addingTimeInterval(delay)
        let presented2 = coordinator.completeDeferredReopen(token: token2, hasVisibleWindows: false, now: presentedAt2)
        #expect(presented2)

        let lateEffect = coordinator.handleNotificationClick(
            opensStandaloneWindow: true,
            now: presentedAt2.addingTimeInterval(ReopenNotificationCoordinator.defaultMainWindowDismissWindow + 0.1)
        )
        #expect(!lateEffect.shouldDismissMainWindow)
    }

    @Test("已有可见窗口时忽略 reopen，延迟到期时若已有可见窗口也不再弹主窗口")
    func ignoresWhenWindowsAreVisible() {
        var coordinator = ReopenNotificationCoordinator()
        let t0 = Date(timeIntervalSince1970: 5_000)

        #expect(coordinator.handleReopen(hasVisibleWindows: true, now: t0) == .ignore)

        guard case .deferMainWindow(let token, let delay) = coordinator.handleReopen(hasVisibleWindows: false, now: t0) else {
            Issue.record("预期延迟打开主窗口")
            return
        }
        let shouldPresent = coordinator.completeDeferredReopen(token: token, hasVisibleWindows: true, now: t0.addingTimeInterval(delay))
        #expect(!shouldPresent)
    }
}
