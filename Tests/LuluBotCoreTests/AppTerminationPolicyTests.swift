import Testing
@testable import LuluBotCore

@Suite("主应用退出决策")
struct AppTerminationPolicyTests {
    /// 对应 macOS `kAELogOut`（'logo'）
    private static let logoutQuitReason: UInt32 = 0x6C6F_676F

    @Test("允许退出标记开启时：无论来源一律立即退出")
    func allowsTerminationWhenFlagIsSet() {
        #expect(AppTerminationPolicy.decide(allowTermination: true, senderBundleID: nil, quitReason: nil) == .terminateNow)
        #expect(
            AppTerminationPolicy.decide(
                allowTermination: true,
                senderBundleID: AppTerminationPolicy.dockBundleIdentifier,
                quitReason: nil
            ) == .terminateNow
        )
    }

    @Test("程序坞常规退出（无系统关机/注销原因）：拦截并收起到菜单栏")
    func interceptsDockQuitToRetreatToMenuBar() {
        #expect(
            AppTerminationPolicy.decide(
                allowTermination: false,
                senderBundleID: AppTerminationPolicy.dockBundleIdentifier,
                quitReason: nil
            ) == .retreatToMenuBar
        )
        #expect(
            AppTerminationPolicy.decide(
                allowTermination: false,
                senderBundleID: AppTerminationPolicy.dockBundleIdentifier,
                quitReason: 0
            ) == .retreatToMenuBar
        )
    }

    @Test("程序坞携带系统注销/关机原因时：不拦截，允许立即退出")
    func allowsDockQuitWithSystemReason() {
        #expect(
            AppTerminationPolicy.decide(
                allowTermination: false,
                senderBundleID: AppTerminationPolicy.dockBundleIdentifier,
                quitReason: Self.logoutQuitReason
            ) == .terminateNow
        )
    }

    @Test("外部退出（如 Homebrew osascript quit 或其他进程）：不拦截，允许立即退出")
    func allowsExternalQuitRequests() {
        #expect(AppTerminationPolicy.decide(allowTermination: false, senderBundleID: nil, quitReason: nil) == .terminateNow)
        #expect(
            AppTerminationPolicy.decide(
                allowTermination: false,
                senderBundleID: "com.apple.Terminal",
                quitReason: nil
            ) == .terminateNow
        )
    }
}
