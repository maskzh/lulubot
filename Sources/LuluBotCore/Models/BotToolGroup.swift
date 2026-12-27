import Foundation

/// LuluBot 内置 MCP 工具分组：区分「核心必需（不可关闭）」与「Bot 级别可选能力」
public enum BotToolGroup: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// 核心通信（reply / post / bot_profile_update，及 Lead 的 Bot 管理），始终开启不可关闭
    case core
    /// 长期记忆（bot_memory_*）与会话开始时的记忆召回
    case memory
    /// Bot 间协作（bot_list / bot_message_send）
    case collaboration
    /// A2UI 交互卡片与表格/图表（render）
    case cards
    /// 制品基础组：发布与管理网页等制品（artifact_publish / artifact_list / artifact_read / artifact_delete）
    case artifacts
    /// 原生持久化定时任务（schedule_*）
    case schedules
    /// 编码子代理编排（subagent_*）
    case subagents
    /// 苹果服务（提醒事项、日历、备忘录、快捷指令、剪贴板与打开应用/链接）
    case appleServices
    /// 图片制品（需开启 Magpie，artifact_image_generate）
    case artifactImage
    /// 视频制品（需开启 Magpie，artifact_video_generate）
    case artifactVideo
    /// Magpie 联网搜索
    case magpieSearch

    public var id: String { rawValue }

    /// 是否为维持 Bot 正常通信所必需的基础工具组（不可在 Bot 级别关闭）
    public var isRequired: Bool {
        self == .core
    }

    /// 可按 Bot 单独开关的能力组（按展示顺序排列）
    public static var optionalGroups: [BotToolGroup] {
        allCases.filter { !$0.isRequired }
    }

    /// 新建 Bot 默认启用的可选能力白名单
    public static let defaultEnabledGroups: Set<BotToolGroup> = [.memory, .collaboration, .cards]

    /// 新建 Bot 默认关闭的可选能力组（全部可选组扣除默认启用白名单）
    public static let defaultDisabledGroups: Set<BotToolGroup> = Set(optionalGroups).subtracting(defaultEnabledGroups)

    /// 是否需要启用 Magpie 扩展才显示的能力组
    public var requiresMagpie: Bool {
        switch self {
        case .artifactImage, .artifactVideo, .magpieSearch: return true
        default: return false
        }
    }

    /// 当前设置下可按 Bot 开关的能力组（未启用 Magpie 扩展时隐藏 Magpie 能力）
    public static func availableGroups(magpieEnabled: Bool) -> [BotToolGroup] {
        optionalGroups.filter { magpieEnabled || !$0.requiresMagpie }
    }

    public var title: String {
        switch self {
        case .core: return L("核心通信", "Core Messaging")
        case .cards: return L("交互卡片", "Interactive Cards")
        case .artifacts: return L("制品", "Artifacts")
        case .collaboration: return L("Bot 协作", "Bot Collaboration")
        case .schedules: return L("定时任务", "Scheduled Tasks")
        case .subagents: return L("编码子代理", "Coding Subagents")
        case .memory: return L("记忆", "Memory")
        case .appleServices: return L("苹果服务", "Apple Services")
        case .artifactImage: return L("图片制品", "Image Artifacts")
        case .artifactVideo: return L("视频制品", "Video Artifacts")
        case .magpieSearch: return L("搜索", "Web Search")
        }
    }

    public var summary: String {
        switch self {
        case .core: return L("回复消息、过程汇报与资料更新", "Reply, progress updates, and profile editing")
        case .cards: return L("表单提问、表格与图表卡片", "Forms, tables, and chart cards")
        case .artifacts: return L("发布与管理网页等制品", "Publish and manage web pages and other artifacts")
        case .collaboration: return L("查看其他 Bot 并跨 Bot 派发消息", "List other Bots and delegate tasks")
        case .schedules: return L("创建与管理持久化定时任务", "Create and manage persistent schedules")
        case .subagents: return L("在代码仓库启动并编排独立子代理", "Launch and orchestrate coding subagents")
        case .memory: return L("记住长期有用的事实，会话开始时自动召回", "Remember lasting facts and recall them when a session starts")
        case .appleServices: return L("提醒事项、日历、备忘录等系统能力", "Reminders, Calendar, Notes, and system tools")
        case .artifactImage: return L("根据文字描述生成或编辑图片制品", "Generate or edit image artifacts from text prompts")
        case .artifactVideo: return L("根据文字描述生成视频制品", "Generate video artifacts from text prompts")
        case .magpieSearch: return L("联网搜索并抓取网页内容", "Search the web and fetch pages")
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
        case .artifactImage: return "photo.on.rectangle"
        case .artifactVideo: return "video"
        case .magpieSearch: return "magnifyingglass"
        }
    }
}
