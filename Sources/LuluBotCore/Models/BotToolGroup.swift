import Foundation

/// LuluBot 内置 MCP 工具分组：区分「核心必需（不可关闭）」与「Bot 级别可选能力」
public enum BotToolGroup: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// 核心通信（reply / post / update_profile，及 Lead 的 Bot 管理），始终开启不可关闭
    case core
    /// A2UI 交互卡片与表格/图表（render_card）
    case cards
    /// 沙箱网页作品（publish_artifact / list_artifacts / read_artifact / delete_artifact）
    case artifacts
    /// Bot 间协作（list_bots / send_message）
    case collaboration
    /// 原生持久化定时任务（schedule_*）
    case schedules
    /// 编码子 Agent 编排（subagent_*）
    case subagents
    /// Apple 提醒事项（reminders_*）
    case reminders
    /// Apple 日历（calendar_*）
    case calendar
    /// Apple 备忘录（notes_*）
    case notes
    /// Apple 快捷指令（shortcuts_*）
    case shortcuts
    /// macOS 剪贴板与打开应用/文件（clipboard_* / system_open）
    case systemControl

    public var id: String { rawValue }

    /// 是否为维持 Bot 正常通信所必需的基础工具组（不可在 Bot 级别关闭）
    public var isRequired: Bool {
        self == .core
    }

    /// 可按 Bot 单独开关的能力组（按展示顺序排列）
    public static var optionalGroups: [BotToolGroup] {
        allCases.filter { !$0.isRequired }
    }

    public var title: String {
        switch self {
        case .core: return L("核心通信", "Core Messaging")
        case .cards: return L("交互卡片", "Interactive Cards")
        case .artifacts: return "Artifacts"
        case .collaboration: return L("Bot 协作", "Bot Collaboration")
        case .schedules: return L("定时任务", "Scheduled Tasks")
        case .subagents: return L("编码子 Agent", "Coding Subagents")
        case .reminders: return L("提醒事项", "Reminders")
        case .calendar: return L("日历", "Calendar")
        case .notes: return L("备忘录", "Notes")
        case .shortcuts: return L("快捷指令", "Shortcuts")
        case .systemControl: return L("剪贴板与打开", "Clipboard & Open")
        }
    }

    public var summary: String {
        switch self {
        case .core: return L("回复消息、过程汇报与资料更新", "Reply, progress updates, and profile editing")
        case .cards: return L("表单提问、表格与图表卡片", "Forms, tables, and chart cards")
        case .artifacts: return L("发布可交互网页、原型与可视化报告", "Publish interactive HTML pages and visual reports")
        case .collaboration: return L("查看其他 Bot 并跨 Bot 派发消息", "List other Bots and delegate tasks")
        case .schedules: return L("创建与管理持久化定时任务", "Create and manage persistent schedules")
        case .subagents: return L("在代码仓库启动并编排独立子 Agent", "Launch and orchestrate coding subagents")
        case .reminders: return L("查看、新建与完成 Apple 提醒事项", "View, create, and complete Apple Reminders")
        case .calendar: return L("查询与创建 Apple 日历日程", "Query and create Apple Calendar events")
        case .notes: return L("搜索与新建 Apple 备忘录", "Search and create Apple Notes")
        case .shortcuts: return L("列出并运行 Apple 快捷指令", "List and run Apple Shortcuts")
        case .systemControl: return L("读写剪贴板与打开链接/文件/应用", "Read/write clipboard and open links or apps")
        }
    }

    public var systemImage: String {
        switch self {
        case .core: return "bubble.left.and.bubble.right"
        case .cards: return "rectangle.on.rectangle"
        case .artifacts: return "safari"
        case .collaboration: return "person.2"
        case .schedules: return "clock"
        case .subagents: return "terminal"
        case .reminders: return "checklist"
        case .calendar: return "calendar"
        case .notes: return "note.text"
        case .shortcuts: return "bolt.fill"
        case .systemControl: return "macwindow"
        }
    }
}
