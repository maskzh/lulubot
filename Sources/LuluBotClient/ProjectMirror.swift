import Foundation
import LuluBotCore
/// 项目成员身份：Lead 在前，其次项目角色，最后受邀长期角色
/// 项目成员身份：Lead 优先于项目角色，其次为受邀长期角色
public enum ProjectMemberKind: String, Equatable, Sendable {
    /// 项目 lead
    case lead
    /// 项目内创建的角色（`Bot.projectId == project.id`）
    case projectRole
    /// 受邀加入的长期角色（记录在 `project.memberBotIds`）
    case invited
}

/// 项目成员及其身份
public struct ProjectMember: Identifiable, Equatable, Sendable {
    public let bot: Bot
    public let role: ProjectMemberKind

    public var id: String { bot.id }

    public init(bot: Bot, role: ProjectMemberKind) {
        self.bot = bot
        self.role = role
    }
}

/// 项目内某成员及其开放话题分组
public struct ProjectMemberSection: Identifiable, Equatable, Sendable {
    public let bot: Bot
    public let role: ProjectMemberKind
    public let threads: [ThreadSwitchItem]

    public var id: String { bot.id }

    public init(bot: Bot, role: ProjectMemberKind, threads: [ThreadSwitchItem]) {
        self.bot = bot
        self.role = role
        self.threads = threads
    }
}

/// 项目概览摘要（列表行与侧栏项目项共用）
public struct ProjectOverview: Identifiable, Equatable, Sendable {
    public let project: Project
    public let leadName: String?
    public let memberCount: Int
    public let progress: ProjectProgressCounts
    public let isBusy: Bool
    public let unreadCount: Int

    public var id: String { project.id }

    public init(
        project: Project,
        leadName: String?,
        memberCount: Int,
        progress: ProjectProgressCounts,
        isBusy: Bool,
        unreadCount: Int
    ) {
        self.project = project
        self.leadName = leadName
        self.memberCount = memberCount
        self.progress = progress
        self.isBusy = isBusy
        self.unreadCount = unreadCount
    }
}

/// 项目进展清单各状态计数
public struct ProjectProgressCounts: Equatable, Sendable {
    public let blocked: Int
    public let doing: Int
    public let todo: Int
    public let done: Int

    public init(blocked: Int, doing: Int, todo: Int, done: Int) {
        self.blocked = blocked
        self.doing = doing
        self.todo = todo
        self.done = done
    }

    /// 卡片总数
    public var total: Int { blocked + doing + todo + done }
    /// 存在受阻或进行中的卡片
    public var hasActive: Bool { blocked + doing > 0 }
}

extension EngineMirror {
    // MARK: - 项目查询

    /// 按项目 ID 查找项目
    public func project(id: String) -> Project? {
        projects.first { $0.id == id }
    }

    /// 话题所属项目
    public func project(for thread: BotThread) -> Project? {
        thread.projectId.flatMap { project(id: $0) }
    }

    /// 话题 ID 所属项目
    public func project(forThreadId threadId: String) -> Project? {
        thread(id: threadId).flatMap { project(for: $0) }
    }

    /// 取镜像中的最新项目记录（调用方传入的 Project 可能已过期）
    private func liveProject(_ project: Project) -> Project {
        self.project(id: project.id) ?? project
    }

    /// 活跃项目（按创建时间升序，保持侧栏稳定顺序）
    public var activeProjects: [Project] {
        projects.filter { $0.status == .active }.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id < rhs.id
        }
    }

    /// 已归档项目（最近归档在前）
    public var archivedProjects: [Project] {
        projects.filter { $0.status == .archived }.sorted { lhs, rhs in
            let l = lhs.archivedAt ?? lhs.createdAt
            let r = rhs.archivedAt ?? rhs.createdAt
            if l != r { return l > r }
            return lhs.id < rhs.id
        }
    }

    /// 项目是否已归档（只读展示）
    public func isArchived(_ project: Project) -> Bool {
        project.status == .archived
    }

    /// 话题是否处于已归档项目的只读态
    public func isReadOnlyProjectThread(_ threadId: String) -> Bool {
        guard let thread = thread(id: threadId), let project = project(for: thread) else { return false }
        return project.status == .archived
    }

    // MARK: - 成员反查与话题分组

    /// 项目成员（Lead 在前，其后项目角色，最后受邀长期角色）
    public func members(of project: Project) -> [ProjectMember] {
        let project = liveProject(project)
        var seen: Set<String> = []
        var result: [ProjectMember] = []
        func append(_ bot: Bot, _ role: ProjectMemberKind) {
            guard seen.insert(bot.id).inserted else { return }
            result.append(ProjectMember(bot: bot, role: role))
        }
        if let lead = bots.first(where: { $0.id == project.leadBotId }) {
            append(lead, .lead)
        }
        for bot in bots where bot.projectId == project.id {
            append(bot, .projectRole)
        }
        for id in project.memberBotIds {
            guard let bot = bots.first(where: { $0.id == id }), bot.projectId == nil else { continue }
            append(bot, .invited)
        }
        return result
    }

    /// 项目成员的 Bot 列表（顺序同 `members(of:)`）
    public func projectMembers(of project: Project) -> [Bot] {
        members(of: project).map(\.bot)
    }

    /// 项目内按成员分组的开放话题（Lead → 项目角色 → 受邀长期角色）
    public func memberSections(for project: Project) -> [ProjectMemberSection] {
        members(of: project).map { member in
            let threads = projectThreads(for: project, botId: member.bot.id).map { thread in
                ThreadSwitchItem(
                    thread: thread,
                    unreadCount: unreadCount(for: thread.id),
                    isBusy: isThreadBusy(thread.id)
                )
            }
            return ProjectMemberSection(bot: member.bot, role: member.role, threads: threads)
        }
    }

    /// 可邀请加入项目的长期角色（排除 lead、项目角色与已在受邀列表中的成员）
    public func inviteCandidates(for project: Project) -> [Bot] {
        let project = liveProject(project)
        return longTermBots.filter { bot in
            bot.id != project.leadBotId && !project.memberBotIds.contains(bot.id)
        }
    }

    // MARK: - 项目内话题

    /// 项目内开放话题（可限定成员），默认话题置顶，其余按最近活跃倒序
    public func projectThreads(for project: Project, botId: String? = nil) -> [BotThread] {
        let project = liveProject(project)
        return threads.filter { thread in
            thread.isOpen && thread.projectId == project.id && (botId == nil || thread.botId == botId)
        }.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            if lhs.lastActiveAt != rhs.lastActiveAt { return lhs.lastActiveAt > rhs.lastActiveAt }
            return lhs.id < rhs.id
        }
    }

    /// 点击项目时的默认落点：Lead 在本项目内的首选话题（没有则为 nil）
    public func projectLandingThread(for project: Project) -> BotThread? {
        projectThreads(for: project, botId: project.leadBotId).first
    }

    /// 某成员在项目内的默认落点话题（默认话题优先，其次最近活跃）
    public func defaultProjectThread(for botId: String, in project: Project) -> BotThread? {
        projectThreads(for: project, botId: botId).first
    }

    // MARK: - 汇总忙闲与未读

    /// 项目汇总运行态：任一项目话题阻塞优先，其次工作中 / 运行中 / 空闲
    public func status(of project: Project) -> BotRuntimeStatus {
        let project = liveProject(project)
        let statuses = projectThreads(for: project).map { status(of: $0) }
        if let blocked = statuses.first(where: { $0.state == .blocked }) { return blocked }
        if let working = statuses.first(where: { $0.state == .working || $0.state == .running }) { return working }
        if let idle = statuses.first(where: { $0.state == .idle }) { return idle }
        return statuses.first ?? .init(state: .offline)
    }

    /// 项目是否忙：任一项目话题有未完成任务或处于工作中 / 待处理
    public func isProjectBusy(_ project: Project) -> Bool {
        let project = liveProject(project)
        return projectThreads(for: project).contains { isThreadBusy($0.id) }
    }

    /// 项目未读数：项目内开放话题的未读之和
    public func unreadCount(for project: Project) -> Int {
        let project = liveProject(project)
        return projectThreads(for: project).reduce(0) { $0 + unreadCount(for: $1.id) }
    }

    /// 项目概览摘要（Lead 名、成员数、进展计数、忙闲与未读）
    public func projectOverview(for project: Project) -> ProjectOverview {
        let project = liveProject(project)
        return ProjectOverview(
            project: project,
            leadName: bots.first { $0.id == project.leadBotId }?.name,
            memberCount: members(of: project).count,
            progress: projectProgressCounts(for: project),
            isBusy: isProjectBusy(project),
            unreadCount: unreadCount(for: project)
        )
    }

    // MARK: - 看板进展清单

    /// 项目看板卡片（受阻 → 进行中 → 待办 → 已完成，同状态保持服务端顺序）
    public func projectCards(for project: Project) -> [BoardCard] {
        let project = liveProject(project)
        let cards = projectBoards[project.id]?.cards ?? []
        return cards.enumerated().sorted { lhs, rhs in
            let lRank = lhs.element.status.progressRank
            let rRank = rhs.element.status.progressRank
            if lRank != rRank { return lRank < rRank }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 项目进展清单各状态计数
    public func projectProgressCounts(for project: Project) -> ProjectProgressCounts {
        let project = liveProject(project)
        let cards = projectBoards[project.id]?.cards ?? []
        return ProjectProgressCounts(
            blocked: cards.filter { $0.status == .blocked }.count,
            doing: cards.filter { $0.status == .doing }.count,
            todo: cards.filter { $0.status == .todo }.count,
            done: cards.filter { $0.status == .done }.count
        )
    }

    /// 卡片对应的负责话题：优先卡片绑定话题，其次负责人当前在该项目内的开放话题
    public func projectThreadId(for card: BoardCard, in project: Project) -> String? {
        let project = liveProject(project)
        if let bound = card.threadId?.trimmingCharacters(in: .whitespacesAndNewlines), !bound.isEmpty,
           let thread = thread(id: bound), thread.isOpen, thread.projectId == project.id {
            return thread.id
        }
        guard card.ownerBotId != BoardCard.userActorId else { return nil }
        return projectThreads(for: project, botId: card.ownerBotId).first?.id
    }
}
