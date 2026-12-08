import Foundation
import Observation

/// 对话时间线条目：一个任务展开为主消息、补充（插话）、各条回复、失败 / 停止提示，统一按时间排列。
/// 条目没有紧跟在同一任务之后时（中间插入了别的任务），回复带上原消息引用。
public enum TranscriptEntry: Identifiable, Equatable, Sendable {
    case user(DispatchTask)
    case followUp(DispatchTask, TaskFollowUp)
    /// postIndex：带 task_id 的 post 过程说明在任务中的序号（nil 为最终 reply 或 Bot 主动消息）
    case reply(DispatchTask, TaskReply, quote: String?, postIndex: Int?)
    /// 失败 / 停止状态行：紧贴该任务最后一条用户消息
    case notice(DispatchTask)
    case reset(DispatchTask)

    /// 回复引用摘要的最大长度
    private static let quoteMaxLength = 40

    public var id: String {
        switch self {
        case .user(let task): return "u-\(task.id)"
        case .followUp(_, let followUp): return "f-\(followUp.id)"
        case .reply(let task, _, _, let postIndex): return postIndex.map { "p-\(task.id)-\($0)" } ?? "r-\(task.id)"
        case .notice(let task): return "n-\(task.id)"
        case .reset(let task): return "x-\(task.id)"
        }
    }

    public var task: DispatchTask {
        switch self {
        case .user(let task), .followUp(let task, _), .reply(let task, _, _, _), .notice(let task), .reset(let task):
            return task
        }
    }

    public var date: Date {
        switch self {
        case .user(let task), .reset(let task): return task.createdAt
        case .followUp(_, let followUp): return followUp.createdAt
        case .reply(_, let reply, _, _): return reply.createdAt
        case .notice(let task): return task.followUps.last?.createdAt ?? task.createdAt
        }
    }

    public var isUser: Bool {
        switch self {
        case .user, .followUp: return true
        default: return false
        }
    }

    public var isReset: Bool {
        if case .reset = self { return true } else { return false }
    }

    public var isReply: Bool {
        if case .reply = self { return true } else { return false }
    }

    public var isPost: Bool {
        if case .reply(_, _, _, let postIndex) = self { return postIndex != nil } else { return false }
    }

    public var isNotice: Bool {
        if case .notice = self { return true } else { return false }
    }

    public static func timeline(for tasks: [DispatchTask]) -> [TranscriptEntry] {
        var raw: [TranscriptEntry] = []
        raw.reserveCapacity(tasks.count * 2)
        for task in tasks {
            if task.imSource?.showInDesktopTranscript == false {
                continue
            }
            if task.status == .contextReset {
                raw.append(.reset(task))
                continue
            }
            // Bot 主动消息与群成员任务没有用户消息，只显示它的正文
            if !task.isProactive && !task.isGroupMemberTask {
                raw.append(.user(task))
                raw += task.followUps.map { .followUp(task, $0) }
            }
            if task.status == .failed || task.status == .cancelled {
                raw.append(.notice(task))
            }
            raw += task.postReplies.enumerated().map { .reply(task, $1, quote: nil, postIndex: $0) }
            // 回传给其他 Bot 的回复只在发起方的对话里显示（胶囊），这里不重复展示
            if let reply = task.reply, task.fromBotId == nil {
                raw.append(.reply(task, reply, quote: nil, postIndex: nil))
            }
        }
        // 稳定排序：时间相同保持任务内原有先后
        let sorted = raw.enumerated().sorted { lhs, rhs in
            let l = lhs.element.date, r = rhs.element.date
            return l == r ? lhs.offset < rhs.offset : l < r
        }.map(\.element)

        return sorted.enumerated().map { index, entry in
            let previousTaskId = index > 0 ? sorted[index - 1].task.id : nil
            guard previousTaskId != entry.task.id, !entry.task.isProactive, !entry.task.isGroupMemberTask,
                  case .reply(let task, let reply, _, let postIndex) = entry else { return entry }
            return .reply(task, reply, quote: quoteSnippet(task.userFacingPrompt), postIndex: postIndex)
        }
    }

    private static func quoteSnippet(_ prompt: String) -> String {
        let singleLine = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard singleLine.count > quoteMaxLength else { return singleLine }
        return String(singleLine.prefix(quoteMaxLength)) + "…"
    }
}

/// 时间线条目的语义底部间距（由纯逻辑层计算，UI 层映射到 DS.Spacing）
public enum TranscriptSpacingKind: Equatable, Sendable {
    case sm
    case md
    case lg
    case section
}

/// 已展开的扁平时间线行：包含时间分隔线判定、是否最新回复与底部间距，供原生列表直接 O(1) 渲染
public struct TranscriptTimelineItem: Identifiable, Equatable, Sendable {
    /// 两条消息间隔超过该时长时插入时间分隔（30 分钟，对齐系统「信息」）
    public static let defaultSeparatorGap: TimeInterval = 30 * 60

    public let entry: TranscriptEntry
    /// 非 nil 时在条目顶部展示时间分隔标签
    public let timeSeparatorDate: Date?
    /// 是否是首条时间分隔（控制顶部微调间距）
    public let isFirstEntry: Bool
    /// 是否为当前时间线的最后一条正式回复（常驻显示操作栏）
    public let isLatestReply: Bool
    /// 条目底部留白语义
    public let bottomSpacing: TranscriptSpacingKind

    public var id: String { entry.id }

    public init(
        entry: TranscriptEntry,
        timeSeparatorDate: Date?,
        isFirstEntry: Bool,
        isLatestReply: Bool,
        bottomSpacing: TranscriptSpacingKind
    ) {
        self.entry = entry
        self.timeSeparatorDate = timeSeparatorDate
        self.isFirstEntry = isFirstEntry
        self.isLatestReply = isLatestReply
        self.bottomSpacing = bottomSpacing
    }

    public static func build(
        for tasks: [DispatchTask],
        separatorGap: TimeInterval = defaultSeparatorGap
    ) -> [TranscriptTimelineItem] {
        let entries = TranscriptEntry.timeline(for: tasks)
        let latestReplyId = entries.last { $0.isReply && !$0.isPost }?.id
        return entries.enumerated().map { index, entry in
            let previous = index > 0 ? entries[index - 1] : nil
            let next = index + 1 < entries.count ? entries[index + 1] : nil
            let needsSeparator = !entry.isReset && (
                previous.map { entry.date.timeIntervalSince($0.date) > separatorGap } ?? true
            )
            let spacing: TranscriptSpacingKind = {
                if entry.isReply { return entry.isPost ? .md : .lg }
                guard entry.isUser, let next, next.task.id == entry.task.id else { return .section }
                return next.isNotice ? .sm : (next.isReply ? .lg : .section)
            }()
            return TranscriptTimelineItem(
                entry: entry,
                timeSeparatorDate: needsSeparator ? entry.date : nil,
                isFirstEntry: previous == nil,
                isLatestReply: entry.id == latestReplyId,
                bottomSpacing: spacing
            )
        }
    }
}

/// 对话流显式跳转定位目标（点击「回复」引用标签或已发送气泡中的 `.quote` 胶囊）
public enum TranscriptJumpTarget: Equatable, Hashable, Sendable {
    /// 定位到指定任务的主用户消息行（row ID 为 `u-<taskId>`）
    case userMessage(taskId: String)
    /// 定位到指定任务下的单条追发用户消息行（row ID 为 `f-<followUpId>`）
    case followUp(taskId: String, followUpId: String)
    /// 定位到指定任务正式回复的首行（replyId 为 `r-<taskId>` 的首个扁平行）
    case reply(taskId: String)

    public var taskId: String {
        switch self {
        case .userMessage(let taskId), .followUp(let taskId, _), .reply(let taskId):
            return taskId
        }
    }

    /// 对应的 `TranscriptEntry.id`
    public var entryId: String {
        switch self {
        case .userMessage(let taskId): return "u-\(taskId)"
        case .followUp(_, let followUpId): return "f-\(followUpId)"
        case .reply(let taskId): return "r-\(taskId)"
        }
    }

    /// 判断某条扁平渲染行是否归属该跳转目标（用于短暂聚焦高亮）
    public func matches(rowId: String, replyId: String?) -> Bool {
        switch self {
        case .userMessage, .followUp:
            return rowId == entryId
        case .reply:
            return replyId == entryId
        }
    }
}

/// 跳转定位后的短暂聚焦脉冲状态：仅由行脉冲修饰器独立观察，正文块零重算
@MainActor
@Observable
public final class JumpHighlightTracker {
    /// 默认高亮保持时长，覆盖延迟挂载行接续动画并在此后自动复位
    public static let defaultHoldDuration: Duration = .milliseconds(800)

    /// 当前高亮的跳转目标（超时后自动复位为 nil）
    public private(set) var highlightedTarget: TranscriptJumpTarget?
    /// 自增脉冲版本号：重复跳转到同一目标时递增，确保动画可再次触发
    public private(set) var pulseRevision: UInt64 = 0

    @ObservationIgnored private let holdDuration: Duration
    @ObservationIgnored private var clearTask: Task<Void, Never>?

    public init(holdDuration: Duration = JumpHighlightTracker.defaultHoldDuration) {
        self.holdDuration = holdDuration
    }

    public func flash(_ target: TranscriptJumpTarget) {
        clearTask?.cancel()
        highlightedTarget = target
        pulseRevision &+= 1
        let revision = pulseRevision
        let duration = holdDuration
        clearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled, let self, self.pulseRevision == revision else { return }
            self.highlightedTarget = nil
            self.clearTask = nil
        }
    }
}

/// 对话流跳转目标解析与历史分页展开计算（纯逻辑，零 UI 依赖）
public enum TranscriptJumpResolver {
    /// 计算包含跳转目标所需的最小可见轮数；目标不存在于当前任务列表时返回 nil
    public static func requiredVisibleLimit(
        for target: TranscriptJumpTarget,
        in tasks: [DispatchTask],
        currentLimit: Int,
        pageSize: Int
    ) -> Int? {
        guard let index = tasks.lastIndex(where: { matchesTask($0, target: target) }) else {
            return nil
        }
        let needed = tasks.count - index
        guard needed > currentLimit else { return currentLimit }
        guard pageSize > 0 else { return needed }
        let extraPages = (needed - currentLimit + pageSize - 1) / pageSize
        return min(tasks.count, currentLimit + extraPages * pageSize)
    }

    /// 在扁平渲染行数组中解析跳转目标对应的首个行 ID
    public static func resolveRowId<Row>(
        for target: TranscriptJumpTarget,
        in rows: [Row],
        rowId: (Row) -> String,
        replyId: (Row) -> String?
    ) -> String? {
        switch target {
        case .userMessage, .followUp:
            let expected = target.entryId
            return rows.first { rowId($0) == expected }.map(rowId)
        case .reply:
            let expectedReplyId = target.entryId
            return rows.first { replyId($0) == expectedReplyId }.map(rowId)
        }
    }

    private static func matchesTask(_ task: DispatchTask, target: TranscriptJumpTarget) -> Bool {
        guard task.id == target.taskId,
              task.imSource?.showInDesktopTranscript != false,
              task.status != .contextReset else {
            return false
        }
        switch target {
        case .userMessage:
            return !task.isProactive && !task.isGroupMemberTask
        case .followUp(_, let followUpId):
            return !task.isProactive && !task.isGroupMemberTask && task.followUps.contains { $0.id == followUpId }
        case .reply:
            return task.reply != nil && task.fromBotId == nil
        }
    }
}

/// 计算内联 A2UI 卡片在对话时间线中的归属位置（纯逻辑，供 BotConversationModel 与单测共用）
public struct TranscriptSurfacePlacement: Equatable, Sendable {
    /// 插在首个可见时间线条目之前的按时间线排布卡片（blocking 与未绑定 interactive）
    public let leading: [BotSurface]
    /// 按时间线条目下标索引，紧跟在该条目之后插入的按时间线排布卡片（blocking 与未绑定 interactive）
    public let afterItemIndex: [Int: [BotSurface]]
    /// 按任务 ID 索引的 interactive 内联卡片（blocking 卡片不随回复挂载，统一按 createdAt 排布）
    public let byTaskId: [String: [BotSurface]]
    /// 所有 interactive 内联卡片按 ID 索引（供 reply.surfaceIds 查找，自动忽略历史数据中混入的 blocking 卡片）
    public let inlineById: [String: BotSurface]

    public static func plan(
        items: [TranscriptTimelineItem],
        surfaces: [BotSurface],
        hasHiddenHistory: Bool = false
    ) -> TranscriptSurfacePlacement {
        let inlineSurfaces = surfaces
            .filter { $0.mode == .interactive || $0.status != .active }
            .sorted { $0.createdAt < $1.createdAt }
        let interactiveSurfaces = inlineSurfaces.filter { $0.mode == .interactive }
        let inlineById = Dictionary(uniqueKeysWithValues: interactiveSurfaces.map { ($0.id, $0) })

        var byTaskId: [String: [BotSurface]] = [:]
        for surface in interactiveSurfaces {
            if let taskId = surface.taskId {
                byTaskId[taskId, default: []].append(surface)
            }
        }

        var visibleTaskIds = Set<String>()
        var replyReferencedIds = Set<String>()
        for item in items {
            visibleTaskIds.insert(item.entry.task.id)
            if case .reply(_, let reply, _, let postIndex) = item.entry, postIndex == nil {
                for sid in reply.surfaceIds ?? [] {
                    replyReferencedIds.insert(sid)
                }
            }
        }

        let earliestVisibleDate = items.first?.entry.date
        let hasReset = items.contains { $0.entry.isReset }

        var leading: [BotSurface] = []
        var afterItemIndex: [Int: [BotSurface]] = [:]

        for surface in inlineSurfaces {
            if surface.mode == .interactive {
                // 绑定了 taskId 的 interactive 卡片只随对应可见任务渲染；任务不在当前窗口时绝不泄露到末尾
                guard surface.taskId == nil else { continue }
                guard !replyReferencedIds.contains(surface.id) else { continue }
            } else if let taskId = surface.taskId {
                // 绑定了 taskId 的 blocking 卡片仅当对应任务在当前可见窗口时按 createdAt 插入，防止更早分页/已裁剪任务的卡片泄露
                guard visibleTaskIds.contains(taskId) else { continue }
            }

            // 存在未加载更早分页或重置分割线时，早于可见窗口起点的未绑定独立卡片不强行挂入
            if surface.taskId == nil,
               let earliest = earliestVisibleDate,
               (hasHiddenHistory || hasReset),
               surface.createdAt < earliest {
                continue
            }

            if let insertAfter = items.lastIndex(where: { $0.entry.date <= surface.createdAt }) {
                afterItemIndex[insertAfter, default: []].append(surface)
            } else {
                leading.append(surface)
            }
        }

        return TranscriptSurfacePlacement(
            leading: leading,
            afterItemIndex: afterItemIndex,
            byTaskId: byTaskId,
            inlineById: inlineById
        )
    }
}
