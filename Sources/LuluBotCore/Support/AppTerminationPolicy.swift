import Foundation

/// 主应用 `applicationShouldTerminate` 的退出决策：区分程序坞「退出」（收起到菜单栏）与外部 / 系统退出（正常结束 GUI 进程）
public enum AppTerminationPolicy {
    /// macOS 程序坞（Dock）的 Bundle Identifier
    public static let dockBundleIdentifier = "com.apple.dock"

    /// 退出决策结果
    public enum Decision: Equatable, Sendable {
        /// 拦截退出，收起窗口回到菜单栏常驻
        case retreatToMenuBar
        /// 允许主应用进程正常退出（不主动停止后台 server 与 herdr-core）
        case terminateNow
    }

    /// 根据显式退出标记、AppleEvent 发送方与系统退出原因（`kAEQuitReason`）决定是否拦截为收起到菜单栏
    public static func decide(
        allowTermination: Bool,
        senderBundleID: String?,
        quitReason: UInt32?
    ) -> Decision {
        guard !allowTermination else { return .terminateNow }
        if senderBundleID == dockBundleIdentifier, (quitReason ?? 0) == 0 {
            return .retreatToMenuBar
        }
        return .terminateNow
    }
}
