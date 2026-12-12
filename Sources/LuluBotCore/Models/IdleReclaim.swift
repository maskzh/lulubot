import Foundation

/// Bot 单聊主会话的空闲回收：长时间空闲的 Agent 终端结束掉，下次有消息时按会话 id 恢复拉起（不动会话标识，续上当前话题）
public enum IdleReclaim {
    /// 主会话空闲多久后回收（秒）
    public static let idleSeconds: TimeInterval = 60 * 60
    /// server 检查空闲回收的间隔（秒）
    public static let checkIntervalSeconds: TimeInterval = 60

    /// 判定一个主会话此刻能否回收：只回收上报空闲且空闲满时限的会话；
    /// 有进行中任务、运行中的子代理、正在代为确认启动提示、正在执行或时限内即将触发的主会话定时任务时都不回收
    public static func shouldReclaim(
        status: BotRuntimeStatus,
        now: Date,
        hasPendingTasks: Bool,
        hasLiveSubagents: Bool,
        isAutoConfirming: Bool,
        nextMainScheduleAt: Date?
    ) -> Bool {
        guard status.state == .idle, let since = status.statusSince,
              now.timeIntervalSince(since) >= idleSeconds else { return false }
        guard !hasPendingTasks, !hasLiveSubagents, !isAutoConfirming, status.activeScheduleId == nil else { return false }
        if let nextMainScheduleAt, nextMainScheduleAt.timeIntervalSince(now) < idleSeconds { return false }
        return true
    }
}
