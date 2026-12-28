import Foundation

/// 单次投递任务的状态
public enum DispatchTaskStatus: String, Codable, Sendable {
    case queued
    case running
    case completed
    case failed
    /// 用户主动停止等待
    case cancelled
    /// 会话上下文已重置（仅在对话流中渲染轻量分割线，保留历史记录）
    case contextReset

    /// 是否仍在等待结果
    public var isPending: Bool { self == .queued || self == .running }
}

/// 任务进行中用户追加的补充消息（插话），与原任务共用 task_id 投递给 Agent
public struct TaskFollowUp: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let prompt: String
    /// 用户实际输入的原文（不含能力前缀）
    public var displayPrompt: String?
    public var segments: [MessageSegment]?
    /// 这条补充带的附件（没有时为 nil）
    public var attachments: MessageAttachments?
    public let createdAt: Date
    /// 用户要求立即发送：投递后按 Agent 补键催它立刻处理（旧数据没有该字段，按普通补充处理）
    public var sendNow: Bool

    public init(
        id: String = DispatchTask.makeTaskId(),
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        attachments: MessageAttachments? = nil,
        createdAt: Date = Date(),
        sendNow: Bool = false
    ) {
        self.id = id
        self.prompt = prompt
        self.displayPrompt = displayPrompt
        self.segments = segments
        self.attachments = attachments
        self.createdAt = createdAt
        self.sendNow = sendNow
    }

    private enum CodingKeys: String, CodingKey {
        case id, prompt, displayPrompt, segments, attachments, createdAt, sendNow
    }

    /// 新增字段一律可缺省解码：新旧版本混跑时互相读得懂
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        prompt = try container.decode(String.self, forKey: .prompt)
        displayPrompt = try container.decodeIfPresent(String.self, forKey: .displayPrompt)
        segments = try container.decodeIfPresent([MessageSegment].self, forKey: .segments)
        attachments = try container.decodeIfPresent(MessageAttachments.self, forKey: .attachments)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        sendNow = try container.decodeIfPresent(Bool.self, forKey: .sendNow) ?? false
    }

    public var userFacingPrompt: String { displayPrompt ?? prompt }
}

/// Agent 通过 reply 回传的结论（一个任务只有一个回复）
public struct TaskReply: Codable, Equatable, Sendable {
    public let text: String
    public let createdAt: Date
    /// 关联的 A2UI 交互卡片 Surface ID 列表（可选，兼容旧 tasks.json）
    public var surfaceIds: [String]?

    public init(text: String, createdAt: Date = Date(), surfaceIds: [String]? = nil) {
        self.text = text
        self.createdAt = createdAt
        self.surfaceIds = surfaceIds
    }
}

/// 任务过程中的一步动作（读文件、运行命令等），回复后可展开查看
public struct TaskStep: Codable, Equatable, Sendable {
    /// 历史旧数据的纯文本步骤描述（新数据为空时使用 kind + detail 渲染）
    public let text: String
    public let createdAt: Date
    /// 工具调用唯一标识（callID）
    public let id: String?
    /// 归一化动作类型；未知字符串宽松回落为 `.callingTool`
    public let kind: BotActivity.Kind?
    /// 动作展示参数（文件名、搜索词、命令摘要等）
    public let detail: String?
    /// 动作结束时间（仅结束时写入）
    public let endedAt: Date?

    public init(
        text: String = "",
        createdAt: Date = Date(),
        id: String? = nil,
        kind: BotActivity.Kind? = nil,
        detail: String? = nil,
        endedAt: Date? = nil
    ) {
        self.text = text
        self.createdAt = createdAt
        self.id = id
        self.kind = kind
        self.detail = detail
        self.endedAt = endedAt
    }

    private enum CodingKeys: String, CodingKey {
        case text, createdAt, id, kind, detail, endedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        id = try container.decodeIfPresent(String.self, forKey: .id)
        kind = try container.decodeIfPresent(BotActivity.Kind.self, forKey: .kind)
        detail = try container.decodeIfPresent(String.self, forKey: .detail)
        endedAt = try container.decodeIfPresent(Date.self, forKey: .endedAt)
    }

    /// 过程详情展示文案：优先 kind + detail，历史旧数据无 kind 时回退展示 text
    public var localizedMessage: String {
        if let kind {
            if kind == .callingTool, detail == nil, !text.isEmpty {
                return text
            }
            return ActivityText.localized(kind: kind, detail: detail)
        }
        if !text.isEmpty {
            return text
        }
        return ActivityText.localized(kind: .callingTool, detail: nil)
    }

    /// 单步耗时展示：仅当有 endedAt 且耗时不少于 1 秒时返回（如 12s / 1m 5s）
    public var durationLabel: String? {
        guard let endedAt else { return nil }
        let interval = endedAt.timeIntervalSince(createdAt)
        guard interval >= 1 else { return nil }
        let total = Int(interval.rounded())
        if total < 60 { return "\(total)s" }
        let (minutes, seconds) = (total / 60, total % 60)
        return seconds == 0 ? "\(minutes)m" : "\(minutes)m \(seconds)s"
    }
}

/// 任务所在这一轮 Agent 工作的进展（由 herdr 的 turn 计数判定，不依赖 Agent 自己声明结束）
public enum TaskTurnProgress: Equatable, Sendable {
    case inProgress
    /// 已回到空闲，但还要再等这么久（秒）确认不是两轮之间的短暂空闲
    case settling(TimeInterval)
    case ended
    /// Agent 进程已退出
    case agentExited
    /// Agent 以报错结束本轮（如用量耗尽），附 Agent 的原话
    case failed(String)
}

/// 投递给 Bot 的任务记录：一条用户消息（可追加补充）+ Agent 的若干回复
public struct DispatchTask: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let botId: String
    public let botName: String
    public let prompt: String
    /// 用户实际输入的原文（不含能力前缀与默认指令），旧记录为空时回退到 prompt
    public var displayPrompt: String?
    /// 结构化消息片段（纯文本 + 内联 @ 标签），用于气泡内一体化渲染与点击预览
    public var segments: [MessageSegment]?
    /// 由其他 Bot 通过 bot_message_send 发起时的发起方 Bot id（完成后结果转交给它）
    public var fromBotId: String?
    /// 消息由其他 Bot 写成时的发送方 Bot id（其他 Bot 的请求、转交回来的回复），界面据此与用户消息区分
    public var senderBotId: String?
    /// 消息由外部 IM 渠道（如飞书）发来时的来源信息（完成后回复自动回传该 IM 会话）
    public var imSource: IMMessageSource?
    /// 任务所属话题 ID（Protocol v12 必填；默认话题等于 Bot ID）
    public var threadId: String
    /// 派单任务来自的发起话题 ID（结果回传到该话题）
    public var fromThreadId: String?
    /// 用户消息带的附件（没有时为 nil）
    public var attachments: MessageAttachments?
    public let createdAt: Date
    public var completedAt: Date?
    public var status: DispatchTaskStatus
    public var followUps: [TaskFollowUp]
    public var reply: TaskReply?
    /// Agent 通过带 task_id 的 post 发来的过程说明（显示为普通回复，不结束任务、不通知、不转交）
    public var postReplies: [TaskReply]
    /// 主动推送消息的来源或定时任务名称：非 nil 表示不带 task_id 的主动消息（空字符串表示无自定义标签），nil 表示普通任务
    public var label: String?
    /// 是否为系统事件触发的任务（如 A2UI 交互卡片回调），在对话流中渲染为居中弱化系统消息而非用户气泡
    public var isSystemEvent: Bool
    /// 任务过程中的动作记录（App 在任务进行中按 Agent 实时动作追加）
    public var steps: [TaskStep]
    /// 最近一条消息送进终端时 herdr 的 turn；turn 超过它且回到空闲即本轮结束（nil：尚未送达）
    public var awaitTurnAfter: Int?
    /// 本轮结束却没有回复时已提醒过 Agent（每个任务只提醒一次，避免循环）
    public var replyReminded: Bool
    public var errorMessage: String?
    /// 终态时 Bot 绑定的 Agent id（切换 Agent 后旧任务保留旧值，旧任务没有该字段）
    public var agentId: String? = nil
    /// 终态时 Agent 的显示名
    public var agentName: String? = nil
    /// 终态时 Agent 的接入方式（如 claudeCode / pi）
    public var integration: String? = nil
    /// 终态时的 Agent 原始会话 id，可直接定位其会话记录文件
    public var agentSessionId: String? = nil
    /// 终态时的 Bot 工作目录（Claude Code 按 cwd 存放会话目录）
    public var cwd: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, botId, botName, prompt, displayPrompt, segments, fromBotId, senderBotId, imSource, threadId, fromThreadId, attachments, createdAt, completedAt
        case status, followUps, reply, postReplies, label, isSystemEvent, steps, awaitTurnAfter, replyReminded, errorMessage
        case agentId, agentName, integration, agentSessionId, cwd
    }

    public init(
        id: String = DispatchTask.makeTaskId(),
        botId: String,
        botName: String,
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        fromBotId: String? = nil,
        senderBotId: String? = nil,
        imSource: IMMessageSource? = nil,
        threadId: String,
        fromThreadId: String? = nil,
        attachments: MessageAttachments? = nil,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        status: DispatchTaskStatus = .queued,
        followUps: [TaskFollowUp] = [],
        reply: TaskReply? = nil,
        postReplies: [TaskReply] = [],
        label: String? = nil,
        isSystemEvent: Bool = false,
        steps: [TaskStep] = [],
        awaitTurnAfter: Int? = nil,
        replyReminded: Bool = false,
        errorMessage: String? = nil,
        agentId: String? = nil,
        agentName: String? = nil,
        integration: String? = nil,
        agentSessionId: String? = nil,
        cwd: String? = nil
    ) {
        self.id = id
        self.botId = botId
        self.botName = botName
        self.prompt = prompt
        self.displayPrompt = displayPrompt
        self.segments = segments
        self.fromBotId = fromBotId
        self.senderBotId = senderBotId
        self.imSource = imSource
        self.threadId = threadId
        self.fromThreadId = fromThreadId
        self.attachments = attachments
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.status = status
        self.followUps = followUps
        self.reply = reply
        self.postReplies = postReplies
        self.label = label
        self.isSystemEvent = isSystemEvent
        self.steps = steps
        self.awaitTurnAfter = awaitTurnAfter
        self.replyReminded = replyReminded
        self.errorMessage = errorMessage
        self.agentId = agentId
        self.agentName = agentName
        self.integration = integration
        self.agentSessionId = agentSessionId
        self.cwd = cwd
    }

    /// 回到空闲后需持续的秒数才算本轮结束：防止 Agent 两轮之间（如处理排队的插话前）的短暂空闲被误判
    public static let turnSettleSeconds: TimeInterval = 2

    /// 单个任务最多保留的过程步数（超出后丢弃最早的，避免记录无限增长）
    public static let maxSteps = 200
    /// 兼容旧版持久化记录的 A2UI 卡片回调 prompt 前缀
    public static let surfaceCallbackPromptPrefix = "[A2UI 卡片回调 "
    /// 主动推送来源标签中可识别的定时任务中英文前缀（渲染时按当前语言统一本地化）
    private static let scheduleLabelPrefixes = [BotSchedule.proactiveLabelPrefix, "Scheduled Task"]
    /// 定时任务前缀与任务名称之间允许的分隔符
    private static let scheduleLabelSeparators: Set<Character> = ["·", ":", "：", "-", "—", "|"]

    /// 根据 Bot 终端的 herdr 状态判断本轮是否结束
    public func turnProgress(with status: BotRuntimeStatus, now: Date = Date()) -> TaskTurnProgress {
        // 送达前（启动中、恢复会话失败后改为全新启动）的退出由投递流程处理
        guard let baseline = awaitTurnAfter else { return .inProgress }
        if status.state == .offline, status.exitCode != nil || status.exitReason != nil { return .agentExited }
        guard status.state == .idle, let turn = status.turn, turn > baseline else {
            return .inProgress
        }
        if let error = status.errorMessage { return .failed(error) }
        guard let since = status.statusSince else { return .ended }
        let remaining = Self.turnSettleSeconds - now.timeIntervalSince(since)
        return remaining > 0 ? .settling(remaining) : .ended
    }

    /// 是否为 Bot 主动推送消息（由单一持久化字段 label 是否非 nil 判定）
    public var isProactive: Bool { label != nil }

    /// 用户本人发的消息（不是 Bot 之间转来、IM 渠道发来、主动推送 / 定时任务）
    public var isUserMessage: Bool {
        senderBotId == nil && fromBotId == nil && imSource == nil && !isProactive
    }

    /// 聊天气泡与列表预览中展示的用户消息（新话题分割线按当前语言实时本地化）
    public var userFacingPrompt: String {
        if status == .contextReset {
            return L("新话题", "New topic")
        }
        return displayPrompt ?? prompt
    }

    /// 是否应在对话流中渲染为系统消息（兼容历史未写入 isSystemEvent 的 A2UI 卡片回调记录）
    public var isSystemMessage: Bool {
        isSystemEvent || prompt.hasPrefix(Self.surfaceCallbackPromptPrefix)
    }

    /// 是否为异步子代理汇报触发的内部唤醒任务（非跨话题派单，senderBotId 为自身 botId 且非空）
    public var isSubagentWake: Bool {
        (fromThreadId ?? "").isEmpty && (fromBotId ?? "").isEmpty && !botId.isEmpty && senderBotId == botId
    }

    /// 所属话题 ID（缺失时回退 Bot 默认话题，对齐服务端 ConversationID 语义）
    public var conversationId: String {
        threadId.isEmpty ? botId : threadId
    }

    public static func makeTaskId() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ts = formatter.string(from: Date())
        let suffix = String(UUID().uuidString.lowercased().prefix(6))
        return "\(ts)-\(suffix)"
    }

    /// 构造一条 Bot 主动消息记录：没有用户消息，以「已有回复的进行中任务」写入，
    /// 由 App 按最终 reply 的逻辑立即完成并通知
    public static func proactiveMessage(for bot: Bot, text: String, label: String? = nil, threadId: String? = nil, at date: Date = Date()) -> DispatchTask {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return DispatchTask(
            id: "post-\(makeTaskId())",
            botId: bot.id,
            botName: bot.name,
            prompt: "",
            threadId: threadId ?? bot.id,
            createdAt: date,
            status: .running,
            reply: TaskReply(text: text, createdAt: date),
            label: trimmed.isEmpty ? "" : trimmed
        )
    }

    /// 主动推送来源标签的本地化展示文本：空标签回落为「主动推送」/「Proactive」，定时任务前缀按当前语言实时切换
    public static func localizedProactiveLabel(_ rawLabel: String?, language: ResolvedLanguage? = nil) -> String {
        let pick: (String, String) -> String = { zh, en in
            if let language {
                return language == .en ? en : zh
            }
            return L(zh, en)
        }
        guard let trimmed = rawLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return pick("主动推送", "Proactive")
        }
        for prefix in scheduleLabelPrefixes {
            guard let range = trimmed.range(of: prefix, options: [.anchored, .caseInsensitive]) else {
                continue
            }
            let remainder = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if remainder.isEmpty {
                return pick("定时任务", "Scheduled Task")
            }
            if let first = remainder.first, scheduleLabelSeparators.contains(first) {
                let taskName = remainder.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines)
                let localizedPrefix = pick("定时任务", "Scheduled Task")
                return taskName.isEmpty ? localizedPrefix : "\(localizedPrefix) · \(taskName)"
            }
        }
        return trimmed
    }

    /// 构造一条「已清空上下文」分割线记录
    public static func contextResetMarker(for bot: Bot, threadId: String? = nil, at date: Date = Date()) -> DispatchTask {
        let label = L("新话题", "New topic")
        return DispatchTask(
            id: "reset-\(makeTaskId())",
            botId: bot.id,
            botName: bot.name,
            prompt: label,
            displayPrompt: label,
            threadId: threadId ?? bot.id,
            createdAt: date,
            completedAt: date,
            status: .contextReset
        )
    }
}

extension DispatchTask {
    /// 后加的字段缺失时取默认值：升级后旧版进程（如会话里仍在运行的 lulubot-mcp）写入的记录照常可读
    private enum LegacyKeys: String, CodingKey {
        case replies
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let decodedBotId = try c.decode(String.self, forKey: .botId)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            botId: decodedBotId,
            botName: try c.decode(String.self, forKey: .botName),
            prompt: try c.decode(String.self, forKey: .prompt),
            displayPrompt: try c.decodeIfPresent(String.self, forKey: .displayPrompt),
            segments: try c.decodeIfPresent([MessageSegment].self, forKey: .segments),
            fromBotId: try c.decodeIfPresent(String.self, forKey: .fromBotId),
            senderBotId: try c.decodeIfPresent(String.self, forKey: .senderBotId),
            imSource: try c.decodeIfPresent(IMMessageSource.self, forKey: .imSource),
            threadId: try c.decodeIfPresent(String.self, forKey: .threadId) ?? decodedBotId,
            fromThreadId: try c.decodeIfPresent(String.self, forKey: .fromThreadId),
            attachments: try c.decodeIfPresent(MessageAttachments.self, forKey: .attachments),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            completedAt: try c.decodeIfPresent(Date.self, forKey: .completedAt),
            status: try c.decode(DispatchTaskStatus.self, forKey: .status),
            followUps: try c.decodeIfPresent([TaskFollowUp].self, forKey: .followUps) ?? [],
            // 旧版本以 replies 数组存放回复，取第一条
            reply: try c.decodeIfPresent(TaskReply.self, forKey: .reply)
                ?? legacy.decodeIfPresent([TaskReply].self, forKey: .replies)?.first,
            postReplies: try c.decodeIfPresent([TaskReply].self, forKey: .postReplies) ?? [],
            label: try c.decodeIfPresent(String.self, forKey: .label),
            isSystemEvent: try c.decodeIfPresent(Bool.self, forKey: .isSystemEvent) ?? false,
            steps: try c.decodeIfPresent([TaskStep].self, forKey: .steps) ?? [],
            awaitTurnAfter: try c.decodeIfPresent(Int.self, forKey: .awaitTurnAfter),
            replyReminded: try c.decodeIfPresent(Bool.self, forKey: .replyReminded) ?? false,
            errorMessage: try c.decodeIfPresent(String.self, forKey: .errorMessage),
            agentId: try c.decodeIfPresent(String.self, forKey: .agentId),
            agentName: try c.decodeIfPresent(String.self, forKey: .agentName),
            integration: try c.decodeIfPresent(String.self, forKey: .integration),
            agentSessionId: try c.decodeIfPresent(String.self, forKey: .agentSessionId),
            cwd: try c.decodeIfPresent(String.self, forKey: .cwd)
        )
    }
}

extension Array where Element == DispatchTask {
    /// 把后台追加步骤后的结果合并进内存列表：只更新 steps，不整条替换，
    /// 避免晚到的结果覆盖期间其他进程写入并已刷新的回复等字段。返回是否有改动
    @discardableResult
    public mutating func mergeSteps(from updated: DispatchTask) -> Bool {
        guard let index = firstIndex(where: { $0.id == updated.id }), self[index].steps != updated.steps else { return false }
        self[index].steps = updated.steps
        return true
    }
}

extension DispatchTask {
    /// 回复是否发应用通知：Bot 间协作的内部回复、飞书等 IM 消息的回复（已在 IM 里回给对方）都不通知
    public var notifiesReply: Bool {
        fromBotId == nil && imSource == nil
    }
}

/// 历史任务分页结果（server 一次「加载更早」的应答）
public struct TaskHistoryPage: Codable, Sendable, Equatable {
    /// 创建时间正序（旧的在前），与客户端列表口径一致
    public var tasks: [DispatchTask]
    /// 随这些任务一起归档的卡片
    public var surfaces: [BotSurface]
    /// 前面是否还有更早的任务
    public var hasMore: Bool

    public init(tasks: [DispatchTask], surfaces: [BotSurface], hasMore: Bool) {
        self.tasks = tasks
        self.surfaces = surfaces
        self.hasMore = hasMore
    }
}

/// 会话消息搜索命中的单条消息
public struct SearchMessageHit: Codable, Sendable, Equatable, Identifiable {
    /// 所属任务 ID
    public var taskId: String
    /// 追发消息 ID（仅追问命中时有值）
    public var followUpId: String?
    /// 过程消息在任务中的序号（仅 kind == "post" 时有值）
    public var postIndex: Int?
    /// 消息角色：user / bot
    public var role: String
    /// 消息类型：prompt / followup / post / reply
    public var kind: String
    /// 发送者名称（Bot 回复时由 server 给出）
    public var sender: String?
    /// 消息全文
    public var text: String
    /// 消息时间
    public var createdAt: Date

    /// 列表唯一标识
    public var id: String {
        "\(taskId)|\(followUpId ?? "")|\(postIndex.map(String.init) ?? "")|\(kind)|\(Int(createdAt.timeIntervalSince1970 * 1000))|\(role)"
    }

    /// 是否为用户发送的消息
    public var isFromUser: Bool { role == "user" }

    /// 命中的消息在会话里的定位目标
    public var jumpTarget: TranscriptJumpTarget {
        switch kind {
        case "followup":
            if let followUpId { return .followUp(taskId: taskId, followUpId: followUpId) }
            return .userMessage(taskId: taskId)
        case "post":
            if let postIndex { return .post(taskId: taskId, postIndex: postIndex) }
            return .reply(taskId: taskId)
        case "reply":
            return .reply(taskId: taskId)
        default:
            return .userMessage(taskId: taskId)
        }
    }

    public init(
        taskId: String,
        followUpId: String? = nil,
        postIndex: Int? = nil,
        role: String,
        kind: String,
        sender: String? = nil,
        text: String,
        createdAt: Date
    ) {
        self.taskId = taskId
        self.followUpId = followUpId
        self.postIndex = postIndex
        self.role = role
        self.kind = kind
        self.sender = sender
        self.text = text
        self.createdAt = createdAt
    }
}

/// 按会话聚合的搜索结果
public struct SearchConversationGroup: Codable, Sendable, Equatable, Identifiable {
    /// 话题 ID（Protocol v12 按话题寻址）
    public var conversationId: String
    /// 话题名称
    public var name: String
    /// 该会话全部命中数（可能大于 hits.count，超出全局上限时被截断）
    public var totalHits: Int
    /// 命中消息（时间倒序）
    public var hits: [SearchMessageHit]

    /// 列表唯一标识
    public var id: String { conversationId }

    public init(
        conversationId: String,
        name: String,
        totalHits: Int,
        hits: [SearchMessageHit]
    ) {
        self.conversationId = conversationId
        self.name = name
        self.totalHits = totalHits
        self.hits = hits
    }
}

/// 会话消息搜索结果
public struct SearchMessagesPage: Codable, Sendable, Equatable {
    /// 按最近命中时间倒序的会话分组
    public var conversations: [SearchConversationGroup]
    /// 全部命中条数（截断前）
    public var totalHits: Int
    /// 是否还有更多命中未返回
    public var hasMore: Bool

    public init(conversations: [SearchConversationGroup], totalHits: Int, hasMore: Bool) {
        self.conversations = conversations
        self.totalHits = totalHits
        self.hasMore = hasMore
    }
}

