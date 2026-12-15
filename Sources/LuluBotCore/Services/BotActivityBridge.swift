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
    }

    public var botId: String
    public var kind: Kind
    public var detail: String?
    /// 本轮已开始的工具步骤数（每次 PreToolUse 自增，回合结束时随活动一起清除）
    public var step: Int?
    /// 推理阶段展示的上一步动作
    public var previousKind: Kind?
    public var previousDetail: String?
    public var updatedAt: Date

    public init(
        botId: String,
        kind: Kind,
        detail: String? = nil,
        step: Int? = nil,
        previousKind: Kind? = nil,
        previousDetail: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.botId = botId
        self.kind = kind
        self.detail = detail
        self.step = step
        self.previousKind = previousKind
        self.previousDetail = previousDetail
        self.updatedAt = updatedAt
    }

    /// 用于界面展示的活动：刚结束的工具在最短展示时长内仍显示该工具动作，之后回到「思考中」
    public func displayed(at now: Date = Date()) -> BotActivity {
        guard kind == .thinking, let previousKind,
              now.timeIntervalSince(updatedAt) < BotActivityBridge.minimumToolDisplaySeconds else { return self }
        return BotActivity(botId: botId, kind: previousKind, detail: previousDetail, step: step, updatedAt: updatedAt)
    }

    /// 思考态的双语短文案：统一「动词 + 对象」、不加「正在」前缀（流光动效本身表达进行中），随 L10n 即时切换
    public var localizedMessage: String {
        let d = (detail?.isEmpty == false) ? detail : nil
        switch kind {
        case .thinking: return L("思考中", "Thinking")
        case .readingFile: return d.map { L("读取 \($0)", "Reading \($0)") } ?? L("读取文件", "Reading file")
        case .editingFile: return d.map { L("编辑 \($0)", "Editing \($0)") } ?? L("编辑文件", "Editing file")
        case .writingFile: return d.map { L("写入 \($0)", "Writing \($0)") } ?? L("写入文件", "Writing file")
        case .runningCommand: return d.map { L("运行 \($0)", "Running \($0)") } ?? L("运行命令", "Running command")
        case .searchingWeb: return L("搜索网页", "Searching the web")
        case .searchingFiles: return L("检索文件", "Searching files")
        case .delegatingSubtask: return L("委派子任务", "Delegating")
        case .preparingReply: return L("整理回复", "Writing reply")
        case .accessingMemory: return L("查阅记忆", "Checking memory")
        case .managingSubagent: return L("协调子代理", "Coordinating subagent")
        case .accessingReminders: return L("查看提醒事项", "Checking Reminders")
        case .accessingCalendar: return L("查看日历", "Checking Calendar")
        case .accessingNotes: return L("查看备忘录", "Checking Notes")
        case .runningShortcut: return L("运行快捷指令", "Running Shortcut")
        case .accessingClipboard: return L("读写剪贴板", "Using clipboard")
        case .openingTarget: return L("打开应用", "Opening app")
        case .askingUser: return L("准备提问", "Preparing a question")
        case .coordinatingBots: return L("协调 Bot", "Coordinating Bots")
        case .callingTool: return d.map { L("调用 \($0)", "Calling \($0)") } ?? L("调用工具", "Calling tool")
        }
    }
}

/// 过程活动展示时长常量（服务端持久化与钩子解析已迁至 Go `server/internal/engine`）
public enum BotActivityBridge {
    /// 工具动作的最短展示时长：读写文件等工具往往只有几十毫秒，工具结束后仍保留其文案这么久，避免一闪而过
    public static let minimumToolDisplaySeconds: TimeInterval = 1.2
    /// 超过该时长未更新的残留活动不再展示（防止异常退出遗留旧文案）
    public static let staleThresholdSeconds: TimeInterval = 300
}
