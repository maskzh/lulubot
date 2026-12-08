import Foundation

/// 一条可计入未读的事件（由任务回复、主动推送、任务失败或待作答 blocking 卡片归一化生成）
public struct UnreadEvent: Equatable, Sendable {
    /// 事件判定时间戳
    public let date: Date
    /// 对应的对话时间线条目 ID（`TranscriptEntry.id`；浮层 blocking 卡片不在时间线行内，为 nil）
    public let entryId: String?

    public init(date: Date, entryId: String?) {
        self.date = date
        self.entryId = entryId
    }
}

/// 纯函数未读计算器（Server、Mac 与 iOS 共用同一套判定口径）：
/// - 计未读：单聊正式 `reply`、主动/定时推送 `proactiveMessage`、任务失败（非 Bot 间 / 非 IM）、
///   群聊成员正式回复、待作答的 `blocking` 活跃卡片；
/// - 不计未读：过程 `post(task_id:)`、用户消息/插话/取消/新话题/系统回调、
///   Bot 间协作（`fromBotId != nil` / `senderBotId != nil`）、外部 IM（`imSource != nil`）；
/// - `readCursor == nil`（旧版 server 或缺失游标）时返回 0。
public enum UnreadCalculator {
    /// 手动「标为未读」时相对最新事件时间戳的回退偏移（秒）
    public static let manualUnreadRollbackOffset: TimeInterval = 0.001

    /// 提取指定会话下所有可计未读事件，按时间正序排列
    public static func events(
        for conversationId: String,
        tasks: [DispatchTask],
        surfaces: [BotSurface]
    ) -> [UnreadEvent] {
        var result: [UnreadEvent] = []
        result.reserveCapacity(tasks.count + 2)

        for task in tasks {
            guard (task.groupId ?? task.botId) == conversationId else { continue }
            guard task.fromBotId == nil, task.senderBotId == nil, task.imSource == nil else { continue }
            guard task.status != .contextReset, !task.isSystemMessage else { continue }

            if let reply = task.reply {
                // 单聊正式 reply、主动/定时推送 proactiveMessage、群聊成员正式回复均落在 task.reply
                result.append(UnreadEvent(date: reply.createdAt, entryId: "r-\(task.id)"))
            } else if task.status == .failed {
                let failedDate = task.completedAt ?? task.createdAt
                result.append(UnreadEvent(date: failedDate, entryId: "n-\(task.id)"))
            }
        }

        for surface in surfaces {
            guard surface.botId == conversationId,
                  surface.mode == .blocking,
                  surface.status == .active,
                  surface.imSource == nil else {
                continue
            }
            result.append(UnreadEvent(date: surface.createdAt, entryId: nil))
        }

        return result.sorted { lhs, rhs in
            if lhs.date != rhs.date { return lhs.date < rhs.date }
            return (lhs.entryId ?? "") < (rhs.entryId ?? "")
        }
    }

    /// 计算指定会话的未读条数（`readCursor == nil` 时返回 0）
    public static func unreadCount(
        for conversationId: String,
        tasks: [DispatchTask],
        surfaces: [BotSurface],
        readCursor: Date?
    ) -> Int {
        guard let readCursor else { return 0 }
        return events(for: conversationId, tasks: tasks, surfaces: surfaces)
            .reduce(0) { count, event in
                count + (event.date > readCursor ? 1 : 0)
            }
    }

    /// 该会话最新一条可计未读事件的时间戳（无任何可计未读事件时返回 nil）
    public static func latestEventDate(
        for conversationId: String,
        tasks: [DispatchTask],
        surfaces: [BotSurface]
    ) -> Date? {
        events(for: conversationId, tasks: tasks, surfaces: surfaces).last?.date
    }

    /// 该会话当前未读事件中最新一条的时间戳（无未读时返回 nil）
    public static func latestUnreadEventDate(
        for conversationId: String,
        tasks: [DispatchTask],
        surfaces: [BotSurface],
        readCursor: Date?
    ) -> Date? {
        guard let readCursor else { return nil }
        return events(for: conversationId, tasks: tasks, surfaces: surfaces)
            .last { $0.date > readCursor }?
            .date
    }

    /// 计算手动「标为未读」所需的回退游标（最新可计事件时间减去 `manualUnreadRollbackOffset`）；无可计事件返回 nil
    public static func unreadRollbackCursor(
        for conversationId: String,
        tasks: [DispatchTask],
        surfaces: [BotSurface]
    ) -> Date? {
        latestEventDate(for: conversationId, tasks: tasks, surfaces: surfaces)?
            .addingTimeInterval(-manualUnreadRollbackOffset)
    }

    /// 空白新会话的初始已读游标（比当前整数秒略早，避免同秒内落盘截断亚秒的首条回复被误判已读）
    public static func emptyConversationInitialCursor(now: Date = Date()) -> Date {
        Date(timeIntervalSince1970: floor(now.timeIntervalSince1970) - manualUnreadRollbackOffset)
    }
}
