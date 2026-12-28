import Foundation
import LuluBotCore

/// 项目摘要副标题文案（负责人、成员数与项目级话题汇总）
public enum ProjectSubtitle {
    /// 活跃项目列表第一行副标题：负责人 + 成员数
    public static func forOverview(_ overview: ProjectOverview) -> String {
        var parts: [String] = []
        if let lead = overview.leadName { parts.append(L("负责人：\(lead)", "Lead: \(lead)")) }
        parts.append(L("\(overview.memberCount) 位成员", "\(overview.memberCount) members"))
        return parts.joined(separator: " · ")
    }
    /// 已归档项目列表第一行副标题：已归档 + 负责人 + 服务器名
    public static func forArchived(overview: ProjectOverview, serverName: String?) -> String {
        var parts: [String] = [L("已归档", "Archived")]
        if let lead = overview.leadName { parts.append(L("负责人：\(lead)", "Lead: \(lead)")) }
        if let serverName, !serverName.isEmpty { parts.append(serverName) }
        return parts.joined(separator: " · ")
    }
    /// 活跃项目第二行：纯项目级话题汇总（等你确认 / 工作中的话题数与开放话题数），不展示单个会话动态
    public static func secondaryForOverview(_ overview: ProjectOverview) -> String {
        let open = overview.openThreadCount
        let waiting = overview.waitingConfirmationCount
        let working = overview.workingThreadCount
        if overview.project.status == .archiving {
            return L("正在归档", "Archiving")
        }
        if waiting > 0 && working > 0 {
            return L("\(waiting) 个等你确认 · \(working) 个工作中", "\(waiting) needs input · \(working) working")
        }
        if waiting > 0 {
            return open > waiting
                ? L("\(open) 个会话 · \(waiting) 个等你确认", "\(open) sessions · \(waiting) needs input")
                : L("\(waiting) 个等你确认", "\(waiting) needs input")
        }
        if working > 0 {
            return open > working
                ? L("\(open) 个会话 · \(working) 个工作中", "\(open) sessions · \(working) working")
                : L("\(working) 个工作中", "\(working) working")
        }
        if open > 0 {
            return L("\(open) 个会话", open == 1 ? "1 session" : "\(open) sessions")
        }
        return L("暂无会话", "No sessions yet")
    }
    /// 已归档项目第二行：纯项目级成员数
    public static func secondaryForArchived(_ overview: ProjectOverview) -> String {
        L("\(overview.memberCount) 位成员", "\(overview.memberCount) members")
    }
}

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

    public var subtitle: String { ProjectSubtitle.forOverview(overview) }
    public var secondarySubtitle: String { ProjectSubtitle.secondaryForOverview(overview) }
    public var unreadCount: Int { overview.unreadCount }
    public var isBusy: Bool { overview.isBusy }
    public var hasWaitingConfirmation: Bool { overview.hasWaitingConfirmation }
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
