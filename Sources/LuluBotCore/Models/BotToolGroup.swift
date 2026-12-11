import Foundation

/// LuluBot 内置 MCP 工具分组：区分「核心必需（不可关闭）」与「Bot 级别可选能力」
public enum BotToolGroup: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// 核心通信（reply / post / bot_profile_update，及 Lead 的 Bot 管理），始终开启不可关闭
    case core
    /// A2UI 交互卡片与表格/图表（render）
    case cards
    /// 沙箱网页作品（artifact_publish / artifact_list / artifact_read / artifact_delete）
    case artifacts
    /// Bot 间协作（bot_list / bot_message_send）
    case collaboration
    /// 原生持久化定时任务（schedule_*）
    case schedules
    /// 编码子代理编排（subagent_*）
    case subagents
    /// 长期记忆（bot_memory_*）与会话开始时的记忆召回
    case memory
    /// Apple 服务（提醒事项、日历、备忘录、快捷指令、剪贴板与打开应用/链接）
    case appleServices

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
        case .subagents: return L("编码子代理", "Coding Subagents")
        case .memory: return L("记忆", "Memory")
        case .appleServices: return L("Apple 服务", "Apple Services")
        }
    }

    public var summary: String {
        switch self {
        case .core: return L("回复消息、过程汇报与资料更新", "Reply, progress updates, and profile editing")
        case .cards: return L("表单提问、表格与图表卡片", "Forms, tables, and chart cards")
        case .artifacts: return L("发布可交互网页、原型与可视化报告", "Publish interactive HTML pages and visual reports")
        case .collaboration: return L("查看其他 Bot 并跨 Bot 派发消息", "List other Bots and delegate tasks")
        case .schedules: return L("创建与管理持久化定时任务", "Create and manage persistent schedules")
        case .subagents: return L("在代码仓库启动并编排独立子代理", "Launch and orchestrate coding subagents")
        case .memory: return L("记住长期有用的事实，会话开始时自动召回", "Remember lasting facts and recall them when a session starts")
        case .appleServices: return L("提醒事项、日历、备忘录、快捷指令、剪贴板与打开应用/链接", "Reminders, Calendar, Notes, Shortcuts, clipboard, and opening apps or links")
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
        case .memory: return "brain"
        case .appleServices: return "apple.logo"
        }
    }
}
