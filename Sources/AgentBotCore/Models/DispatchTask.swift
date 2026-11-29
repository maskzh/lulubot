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

/// 投递给 Bot 的任务记录与最终结果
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
    public let resultFilePath: String
    public let createdAt: Date
    public var completedAt: Date?
    public var status: DispatchTaskStatus
    /// 最终展示给用户的结果摘要（Markdown/纯文本）
    public var resultSummary: String?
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
        resultFilePath: String,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        status: DispatchTaskStatus = .queued,
        resultSummary: String? = nil,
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
        self.resultFilePath = resultFilePath
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.status = status
        self.resultSummary = resultSummary
        self.errorMessage = errorMessage
    }

    /// 聊天气泡中展示的用户消息
    public var userFacingPrompt: String {
        displayPrompt ?? prompt
    }

    /// 读取投递时落盘的上下文（选中文字、截图、附件）
    public func loadContext() -> ContextEnvelope? {
        let url = URL(fileURLWithPath: inboxDirPath).appendingPathComponent("context.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ContextEnvelope.self, from: data)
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
            resultFilePath: "",
            createdAt: date,
            completedAt: date,
            status: .contextReset
        )
    }
}
