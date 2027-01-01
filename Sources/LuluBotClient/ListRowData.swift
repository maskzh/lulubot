import Foundation
import LuluBotCore

/// 对话列表行展示数据（Mac 侧栏与 iOS 对话列表共用）：从 Bot 与引擎镜像一次性派生，便于 SwiftUI `Equatable` 差量刷新
public struct ConversationListItemData: Equatable, Sendable {
    public let bot: Bot
    /// 最新消息 / 状态预览文案
    public let subtitle: String
    /// 最近一次动静时间
    public let lastActivity: Date?
    public let isPinned: Bool
    public let unreadCount: Int
    /// 头像徽标状态（聚合私聊话题与子代理）
    public let badgeState: BotRuntimeState
    public let agent: ExternalAgent?
    public let modelSummary: BotModelSummary?
    public let enabledScheduleCount: Int
    public let scheduleAlertLevel: ScheduleAlertLevel?

    public init(
        bot: Bot,
        subtitle: String,
        lastActivity: Date?,
        isPinned: Bool,
        unreadCount: Int,
        badgeState: BotRuntimeState,
        agent: ExternalAgent?,
        modelSummary: BotModelSummary?,
        enabledScheduleCount: Int,
        scheduleAlertLevel: ScheduleAlertLevel?
    ) {
        self.bot = bot
        self.subtitle = subtitle
        self.lastActivity = lastActivity
        self.isPinned = isPinned
        self.unreadCount = unreadCount
        self.badgeState = badgeState
        self.agent = agent
        self.modelSummary = modelSummary
        self.enabledScheduleCount = enabledScheduleCount
        self.scheduleAlertLevel = scheduleAlertLevel
    }
}

/// 项目列表行展示数据（Mac 侧栏与 iOS 项目列表共用）：项目概览、双行副标题与最新活跃时间
public struct ProjectListItemData: Equatable, Sendable {
    public let project: Project
    public let overview: ProjectOverview
    /// 项目最近活跃时间：取项目内开放话题的最新活跃时间
    public let latestActivity: Date?

    public init(project: Project, overview: ProjectOverview, latestActivity: Date?) {
        self.project = project
        self.overview = overview
        self.latestActivity = latestActivity
    }

    /// 搜索与侧栏单行副标题：最紧要会话动态（含负责成员前缀），无会话回退占位
    public var cleanSubtitle: String {
        overview.headline?.displayText ?? L("还没有会话", "No Sessions Yet")
    }
    public var unreadCount: Int { overview.unreadCount }
    public var isBusy: Bool { overview.isBusy }
    public var hasWaitingConfirmation: Bool { overview.hasWaitingConfirmation }
    public var headline: ProjectHomeRow? { overview.headline }
    public var memberBots: [Bot] { overview.memberBots }
    public var enabledScheduleCount: Int { overview.enabledScheduleCount }
    public var hasFailedSchedule: Bool { overview.hasFailedSchedule }

    /// 项目树项目行第二行元信息（Mac 侧栏与 iOS 项目 Tab 共用）：会话数 · 工作中数 · 服务器名，无会话时给出占位
    public func treeSubtitle(serverName: String?) -> String {
        var parts: [String] = []
        let count = overview.openThreadCount
        parts.append(count == 0
            ? L("还没有会话", "No sessions yet")
            : L("\(count) 个会话", count == 1 ? "1 session" : "\(count) sessions"))
        if overview.workingThreadCount > 0 {
            parts.append(L("\(overview.workingThreadCount) 个工作中", "\(overview.workingThreadCount) working"))
        }
        if let serverName, !serverName.isEmpty { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }
}

public extension EngineMirror {
    /// 对话列表行展示数据（各端列表与侧栏同源派生）
    func conversationListItem(for bot: Bot) -> ConversationListItemData {
        ConversationListItemData(
            bot: bot,
            subtitle: ConversationPreview.subtitle(for: bot, mirror: self),
            lastActivity: lastActivity(forBot: bot),
            isPinned: bot.isPinned,
            unreadCount: unreadCount(forBot: bot),
            badgeState: listBadgeState(for: bot),
            agent: agent(for: bot),
            modelSummary: modelSummary(for: bot),
            enabledScheduleCount: enabledScheduleCount(for: bot),
            scheduleAlertLevel: scheduleAlertLevel(for: bot)
        )
    }
}

public extension ServerConversationItem {
    /// 当前会话条目的列表行展示数据
    var listItem: ConversationListItemData {
        connection.session.mirror.conversationListItem(for: target.bot)
    }
}

public extension ServerProjectItem {
    /// 当前项目条目的列表行展示数据（含项目内开放话题最新活跃时间）
    var listItem: ProjectListItemData {
        ProjectListItemData(
            project: project,
            overview: overview,
            latestActivity: connection.session.mirror.projectThreads(projectId: project.id).map(\.lastActiveAt).max()
        )
    }
}
