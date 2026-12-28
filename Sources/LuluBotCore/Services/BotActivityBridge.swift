import Foundation

/// Bot 实时过程活动快照（由服务端钩子通道上报，用于补充未提供 OSC 7501 `msg` 的实时思考态提示）
public struct BotActivity: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case readingFile
        case editingFile
        case writingFile
        case runningCommand
        case searchingWeb
        case searchingFiles
        case delegatingSubtask
        case preparingReply
        case accessingMemory
        case managingSubagent
        case accessingReminders
        case accessingCalendar
        case accessingNotes
        case runningShortcut
        case accessingClipboard
        case openingTarget
        case askingUser
        case coordinatingBots
        case callingTool
        /// 两次工具调用之间的模型推理（附带上一步动作）
        case thinking

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            let raw = (try? container.decode(String.self)) ?? ""
            self = Kind(rawValue: raw) ?? .callingTool
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }
    }

    public var botId: String
    public var kind: Kind
    public var detail: String?
    /// 本轮已开始的工具步骤数（按任务递增，回合结束时随活动一起清除）
    public var step: Int?
    /// 推理阶段展示的上一步动作
    public var previousKind: Kind?
    public var previousDetail: String?
    /// 并行进行中的工具数（仅大于 1 时由服务端填写）
    public var activeCount: Int?
    public var updatedAt: Date

    public init(
        botId: String,
        kind: Kind,
        detail: String? = nil,
        step: Int? = nil,
        previousKind: Kind? = nil,
        previousDetail: String? = nil,
        activeCount: Int? = nil,
        updatedAt: Date = Date()
    ) {
        self.botId = botId
        self.kind = kind
        self.detail = detail
        self.step = step
        self.previousKind = previousKind
        self.previousDetail = previousDetail
        self.activeCount = activeCount
        self.updatedAt = updatedAt
    }

    /// 用于界面展示的活动：刚结束的工具在最短展示时长内仍显示该工具动作，之后回到「思考中」
    public func displayed(at now: Date = Date()) -> BotActivity {
        guard kind == .thinking, let previousKind,
              now.timeIntervalSince(updatedAt) < BotActivityBridge.minimumToolDisplaySeconds else { return self }
        return BotActivity(
            botId: botId,
            kind: previousKind,
            detail: previousDetail,
            step: step,
            activeCount: activeCount,
            updatedAt: updatedAt
        )
    }

    /// 思考态的双语短文案：统一「动词 + 对象」、不加「正在」前缀（流光动效本身表达进行中），随 L10n 即时切换
    public var localizedMessage: String {
        ActivityText.localized(kind: kind, detail: detail, activeCount: activeCount)
    }
}

/// 过程活动与过程步骤共用的双语文案渲染（单一数据源）
public enum ActivityText {
    /// 根据动作类型与参数渲染双语短文案；并行工具（activeCount > 1）追加并行计数
    public static func localized(kind: BotActivity.Kind, detail: String? = nil, activeCount: Int? = nil) -> String {
        let d = (detail?.isEmpty == false) ? detail : nil
        let base: String
        switch kind {
        case .thinking: base = L("思考中", "Thinking")
        case .readingFile: base = d.map { L("读取 \($0)", "Reading \($0)") } ?? L("读取文件", "Reading file")
        case .editingFile: base = d.map { L("编辑 \($0)", "Editing \($0)") } ?? L("编辑文件", "Editing file")
        case .writingFile: base = d.map { L("写入 \($0)", "Writing \($0)") } ?? L("写入文件", "Writing file")
        case .runningCommand: base = d.map { L("运行 \($0)", "Running \($0)") } ?? L("运行命令", "Running command")
        case .searchingWeb: base = d.map { L("搜索 \($0)", "Searching \($0)") } ?? L("搜索网页", "Searching the web")
        case .searchingFiles: base = d.map { L("检索 \($0)", "Searching \($0)") } ?? L("检索文件", "Searching files")
        case .delegatingSubtask: base = d.map { L("委派 \($0)", "Delegating \($0)") } ?? L("委派子任务", "Delegating")
        case .preparingReply: base = L("整理回复", "Writing reply")
        case .accessingMemory: base = L("查阅记忆", "Checking memory")
        case .managingSubagent: base = L("协调子代理", "Coordinating subagent")
        case .accessingReminders: base = L("查看提醒事项", "Checking Reminders")
        case .accessingCalendar: base = L("查看日历", "Checking Calendar")
        case .accessingNotes: base = L("查看备忘录", "Checking Notes")
        case .runningShortcut: base = L("运行快捷指令", "Running Shortcut")
        case .accessingClipboard: base = L("读写剪贴板", "Using clipboard")
        case .openingTarget: base = L("打开应用", "Opening app")
        case .askingUser: base = L("准备提问", "Preparing a question")
        case .coordinatingBots: base = L("协调 Bot", "Coordinating Bots")
        case .callingTool: base = d.map { L("调用 \($0)", "Calling \($0)") } ?? L("调用工具", "Calling tool")
        }
        if let activeCount, activeCount > 1 {
            return L("\(base) 等 \(activeCount) 项", "\(base) +\(activeCount - 1)")
        }
        return base
    }
}

/// 过程活动展示时长常量（服务端持久化与钩子解析已迁至 Go `server/internal/engine`）
public enum BotActivityBridge {
    /// 工具动作的最短展示时长：读写文件等工具往往只有几十毫秒，工具结束后仍保留其文案这么久，避免一闪而过
    public static let minimumToolDisplaySeconds: TimeInterval = 1.2
    /// 超过该时长未更新的残留活动不再展示（防止异常退出遗留旧文案）
    public static let staleThresholdSeconds: TimeInterval = 300
}
