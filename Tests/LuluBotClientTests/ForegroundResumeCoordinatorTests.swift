import Testing
@testable import LuluBotClient

@Suite("前后台重连决策状态机")
struct ForegroundResumeCoordinatorTests {
    @Test("冷启动首次激活不触发回前台重连")
    func coldLaunchDoesNotTriggerResume() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        let onWillEnter = coordinator.handleWillEnterForeground(isConnectionHealthy: false, hasInFlightSend: false)
        #expect(!onWillEnter)
        coordinator.handleDidBecomeInactive(at: t0)
        let onActive = coordinator.handleDidBecomeActive(
            at: t0 + .seconds(5),
            isConnectionHealthy: false,
            isDisconnected: true,
            hasInFlightSend: false
        )
        #expect(!onActive)
    }

    @Test("同一次回前台周期内 willEnterForeground 已触发重连时，即使超过 500ms 后的 active 也不再重复重连")
    func activeAfterWillEnterForegroundDoesNotDoubleReconnect() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        // 完成首次冷启动激活
        _ = coordinator.handleDidBecomeActive(at: t0, isConnectionHealthy: true, isDisconnected: false, hasInFlightSend: false)

        // 进后台后回前台：willEnterForeground 发起唯一一次重连
        coordinator.handleDidEnterBackground()
        let onWillEnter = coordinator.handleWillEnterForeground(isConnectionHealthy: false, hasInFlightSend: false)
        #expect(onWillEnter)

        // 即使 3s 后才到 active 且握手仍在途（remoteConnected == nil，isConnectionHealthy == false），也不得二次重连
        let t1 = t0 + .milliseconds(200)
        coordinator.handleDidBecomeInactive(at: t1)
        let onActive = coordinator.handleDidBecomeActive(
            at: t1 + .seconds(3),
            isConnectionHealthy: false,
            isDisconnected: false,
            hasInFlightSend: false
        )
        #expect(!onActive)
    }

    @Test("未进后台但失焦 >= 2s（如系统弹窗停留）且连接健康时，不误杀健康连接")
    func longInactiveWithHealthyConnectionDoesNotReconnect() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        _ = coordinator.handleDidBecomeActive(at: t0, isConnectionHealthy: true, isDisconnected: false, hasInFlightSend: false)

        coordinator.handleDidBecomeInactive(at: t0)
        let onActive = coordinator.handleDidBecomeActive(
            at: t0 + .seconds(5),
            isConnectionHealthy: true,
            isDisconnected: false,
            hasInFlightSend: false
        )
        #expect(!onActive)
    }

    @Test("在途发送/上传期间即使失焦 >= 2s 也不强行重连")
    func inFlightSendBlocksReconnectOnActive() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        _ = coordinator.handleDidBecomeActive(at: t0, isConnectionHealthy: true, isDisconnected: false, hasInFlightSend: false)

        coordinator.handleDidBecomeInactive(at: t0)
        let onActive = coordinator.handleDidBecomeActive(
            at: t0 + .seconds(4),
            isConnectionHealthy: false,
            isDisconnected: true,
            hasInFlightSend: true
        )
        #expect(!onActive)
    }

    @Test("未进后台且连接不健康时：明确断开或失焦达到阈值触发重连，短暂失焦且正在连接中不打断")
    func unhealthyConnectionReconnectRules() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        _ = coordinator.handleDidBecomeActive(at: t0, isConnectionHealthy: true, isDisconnected: false, hasInFlightSend: false)

        // 正在连接中（未明确断开）+ 短暂失焦 < 2s：不打断
        coordinator.handleDidBecomeInactive(at: t0)
        let shortConnecting = coordinator.handleDidBecomeActive(
            at: t0 + .milliseconds(500),
            isConnectionHealthy: false,
            isDisconnected: false,
            hasInFlightSend: false
        )
        #expect(!shortConnecting)

        // 明确处于断开态：立即重连
        coordinator.handleDidBecomeInactive(at: t0 + .seconds(1))
        let explicitDisconnected = coordinator.handleDidBecomeActive(
            at: t0 + .milliseconds(1200),
            isConnectionHealthy: false,
            isDisconnected: true,
            hasInFlightSend: false
        )
        #expect(explicitDisconnected)

        // 非健康态且失焦 >= 2s：重新校验连接
        coordinator.handleDidBecomeInactive(at: t0 + .seconds(2))
        let longUnhealthy = coordinator.handleDidBecomeActive(
            at: t0 + .seconds(5),
            isConnectionHealthy: false,
            isDisconnected: false,
            hasInFlightSend: false
        )
        #expect(longUnhealthy)
    }

    @Test("从后台恢复若未收到 willEnterForeground 则由 active 兜底重连；切回后台后重置周期标记")
    func backgroundFallbackAndReset() {
        var coordinator = ForegroundResumeCoordinator()
        let t0 = ContinuousClock.now
        _ = coordinator.handleDidBecomeActive(at: t0, isConnectionHealthy: true, isDisconnected: false, hasInFlightSend: false)

        // 直接从 background -> active 兜底触发
        coordinator.handleDidEnterBackground()
        let fallbackActive = coordinator.handleDidBecomeActive(
            at: t0 + .seconds(1),
            isConnectionHealthy: false,
            isDisconnected: false,
            hasInFlightSend: false
        )
        #expect(fallbackActive)

        // willEnterForeground 后中途取消又回后台，再回前台仍能正常重连
        coordinator.handleDidEnterBackground()
        let firstWillEnter = coordinator.handleWillEnterForeground(isConnectionHealthy: false, hasInFlightSend: false)
        #expect(firstWillEnter)
        coordinator.handleDidEnterBackground()
        let secondWillEnter = coordinator.handleWillEnterForeground(isConnectionHealthy: false, hasInFlightSend: false)
        #expect(secondWillEnter)
    }
}
