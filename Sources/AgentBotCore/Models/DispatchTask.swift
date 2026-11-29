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
    /// 这条补充自带上下文的 inbox 目录
    public let inboxDirPath: String
    public let createdAt: Date

    public init(
        id: String = DispatchTask.makeTaskId(),
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        inboxDirPath: String,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.prompt = prompt
        self.displayPrompt = displayPrompt
        self.segments = segments
        self.inboxDirPath = inboxDirPath
        self.createdAt = createdAt
    }

    public var userFacingPrompt: String { displayPrompt ?? prompt }
}

/// Agent 通过 reply 回传的一条消息（一个任务可以有多条：进度汇报与最终结论）
public struct TaskReply: Codable, Equatable, Sendable {
    public let text: String
    /// Agent 声明这是本任务的最终结论（App 据此立即完成任务）
    public let isFinal: Bool
    public let createdAt: Date

    public init(text: String, isFinal: Bool = false, createdAt: Date = Date()) {
        self.text = text
        self.isFinal = isFinal
        self.createdAt = createdAt
    }

    /// 升级后仍在运行的旧版 agentbot-mcp 写入的回复没有 isFinal，按进度处理
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decode(String.self, forKey: .text)
        isFinal = try container.decodeIfPresent(Bool.self, forKey: .isFinal) ?? false
        createdAt = try container.decode(Date.self, forKey: .createdAt)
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
    /// 由其他 Bot 通过 send_message 发起时的发起方 Bot id（完成后结果转交给它）
    public var fromBotId: String?
    public let inboxDirPath: String
    public let createdAt: Date
    public var completedAt: Date?
    public var status: DispatchTaskStatus
    public var followUps: [TaskFollowUp]
    public var replies: [TaskReply]
    /// 最近一条消息送进终端时 herdr 的 turn；turn 超过它且回到空闲即本轮结束（nil：尚未送达）
    public var awaitTurnAfter: Int?
    /// 本轮结束却没有回复时已提醒过 Agent（每个任务只提醒一次，避免循环）
    public var replyReminded: Bool
    public var errorMessage: String?

    public init(
        id: String = DispatchTask.makeTaskId(),
        botId: String,
        botName: String,
        prompt: String,
        displayPrompt: String? = nil,
        segments: [MessageSegment]? = nil,
        fromBotId: String? = nil,
        inboxDirPath: String,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        status: DispatchTaskStatus = .queued,
        followUps: [TaskFollowUp] = [],
        replies: [TaskReply] = [],
        awaitTurnAfter: Int? = nil,
        replyReminded: Bool = false,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.botId = botId
        self.botName = botName
        self.prompt = prompt
        self.displayPrompt = displayPrompt
        self.segments = segments
        self.fromBotId = fromBotId
        self.inboxDirPath = inboxDirPath
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.status = status
        self.followUps = followUps
        self.replies = replies
        self.awaitTurnAfter = awaitTurnAfter
        self.replyReminded = replyReminded
        self.errorMessage = errorMessage
    }

    /// 回到空闲后需持续的秒数才算本轮结束：防止 Agent 两轮之间（如处理排队的插话前）的短暂空闲被误判
    public static let turnSettleSeconds: TimeInterval = 2

    /// Agent 已声明给出最终结论
    public var hasFinalReply: Bool {
        replies.contains(where: \.isFinal)
    }

    /// 第 index 条回复是否为结论（否则是进度）：声明 final 的是结论；
    /// 没声明过结论而由本轮结束兜底完成时，最后一条视为结论
    public func isConclusionReply(at index: Int) -> Bool {
        if replies[index].isFinal { return true }
        return status == .completed && !hasFinalReply && index == replies.count - 1
    }

    /// 全部回复合并成一段（用于通知与转交给发起方 Bot）
    public var combinedReplyText: String? {
        replies.isEmpty ? nil : replies.map(\.text).joined(separator: "\n\n")
    }

    /// 根据 Bot 终端的 herdr 状态判断本轮是否结束
    public func turnProgress(with status: BotRuntimeStatus, now: Date = Date()) -> TaskTurnProgress {
        if status.state == .offline, status.exitCode != nil || status.exitReason != nil { return .agentExited }
        guard let baseline = awaitTurnAfter, status.state == .idle, let turn = status.turn, turn > baseline else {
            return .inProgress
        }
        if let error = status.errorMessage { return .failed(error) }
        guard let since = status.statusSince else { return .ended }
        let remaining = Self.turnSettleSeconds - now.timeIntervalSince(since)
        return remaining > 0 ? .settling(remaining) : .ended
    }

    /// 聊天气泡中展示的用户消息
    public var userFacingPrompt: String {
        displayPrompt ?? prompt
    }

    /// 读取投递时落盘的上下文（选中文字、截图、附件）
    public func loadContext() -> ContextEnvelope? {
        ContextEnvelope.load(inboxDirPath: inboxDirPath)
    }

    public static func makeTaskId() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let ts = formatter.string(from: Date())
        let suffix = String(UUID().uuidString.lowercased().prefix(6))
        return "\(ts)-\(suffix)"
    }

    /// 构造一条「已开启新话题」分割线记录（不占用 inbox 目录）
    public static func contextResetMarker(for bot: Bot, at date: Date = Date()) -> DispatchTask {
        let label = L("已开启新话题", "New topic")
        return DispatchTask(
            id: "reset-\(makeTaskId())",
            botId: bot.id,
            botName: bot.name,
            prompt: label,
            displayPrompt: label,
            inboxDirPath: "",
            createdAt: date,
            completedAt: date,
            status: .contextReset
        )
    }
}

extension ContextEnvelope {
    /// 读取某条消息投递时归档在 inbox 目录里的上下文
    public static func load(inboxDirPath: String) -> ContextEnvelope? {
        let url = URL(fileURLWithPath: inboxDirPath).appendingPathComponent("context.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ContextEnvelope.self, from: data)
    }
}

extension DispatchTask {
    /// 后加的字段缺失时取默认值：升级后旧版进程（如会话里仍在运行的 agentbot-mcp）写入的记录照常可读
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            botId: try c.decode(String.self, forKey: .botId),
            botName: try c.decode(String.self, forKey: .botName),
            prompt: try c.decode(String.self, forKey: .prompt),
            displayPrompt: try c.decodeIfPresent(String.self, forKey: .displayPrompt),
            segments: try c.decodeIfPresent([MessageSegment].self, forKey: .segments),
            fromBotId: try c.decodeIfPresent(String.self, forKey: .fromBotId),
            inboxDirPath: try c.decode(String.self, forKey: .inboxDirPath),
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            completedAt: try c.decodeIfPresent(Date.self, forKey: .completedAt),
            status: try c.decode(DispatchTaskStatus.self, forKey: .status),
            followUps: try c.decodeIfPresent([TaskFollowUp].self, forKey: .followUps) ?? [],
            replies: try c.decodeIfPresent([TaskReply].self, forKey: .replies) ?? [],
            awaitTurnAfter: try c.decodeIfPresent(Int.self, forKey: .awaitTurnAfter),
            replyReminded: try c.decodeIfPresent(Bool.self, forKey: .replyReminded) ?? false,
            errorMessage: try c.decodeIfPresent(String.self, forKey: .errorMessage)
        )
    }
}
