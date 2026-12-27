import Foundation
import LuluBotCore

/// 项目成员身份：Lead 在前，其次项目角色，最后受邀长期角色
public enum ProjectMemberKind: String, Equatable, Sendable {
    case lead
    case projectRole
    case invited
}

/// 项目成员及其在本项目内的开放话题
public struct ProjectMember: Identifiable, Equatable, Sendable {
    public let bot: Bot
    public let role: ProjectMemberKind
    public let threads: [ThreadSwitchItem]
    public var id: String { bot.id }
    public init(bot: Bot, role: ProjectMemberKind, threads: [ThreadSwitchItem] = []) {
        self.bot = bot; self.role = role; self.threads = threads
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
    /// 列表第二行动态摘要（活跃话题状态/最新消息 → 看板卡片 → 项目目录）
    public let latestActivityText: String?
    public var id: String { project.id }
    public init(
        project: Project,
        leadName: String?,
        memberCount: Int,
        progress: ProjectProgressCounts,
        isBusy: Bool,
        unreadCount: Int,
        latestActivityText: String? = nil
    ) {
        self.project = project; self.leadName = leadName; self.memberCount = memberCount
        self.progress = progress; self.isBusy = isBusy; self.unreadCount = unreadCount
        self.latestActivityText = latestActivityText
    }
}

/// 项目进展清单各状态计数（仅保留界面用到的受阻 / 进行中）
public struct ProjectProgressCounts: Equatable, Sendable {
    public let blocked: Int
    public let doing: Int
    /// 受阻与进行中卡片总数
    public var total: Int { blocked + doing }
    public init(blocked: Int, doing: Int) { self.blocked = blocked; self.doing = doing }
}

extension EngineMirror {
    /// 按项目 ID 查找项目
    public func project(id: String) -> Project? { projects.first { $0.id == id } }

    /// 话题所属项目
    public func project(for thread: BotThread) -> Project? { thread.projectId.flatMap(project(id:)) }

    /// 项目区展示项目：活跃与归档中项目（按创建时间升序，保持侧栏稳定顺序）
    public var activeProjects: [Project] {
        projects.filter { $0.status != .archived }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id < $1.id }
    }

    /// 已归档项目（最近归档在前）
    public var archivedProjects: [Project] {
        projects.filter { $0.status == .archived }.sorted { lhs, rhs in
            let l = lhs.archivedAt ?? lhs.createdAt, r = rhs.archivedAt ?? rhs.createdAt
            return l != r ? l > r : lhs.id < rhs.id
        }
    }

    /// 话题是否处于只读项目（归档中或已归档）的只读态
    public func isReadOnlyProjectThread(_ threadId: String) -> Bool {
        guard let thread = thread(id: threadId), let project = project(for: thread) else { return false }
        return project.status != .active
    }

    /// 项目成员（Lead → 项目角色 → 受邀长期角色），附带各自在本项目内的开放话题
    public func members(of projectId: String) -> [ProjectMember] {
        guard let project = project(id: projectId) else { return [] }
        var seen: Set<String> = [], result: [ProjectMember] = []
        func append(_ bot: Bot, _ role: ProjectMemberKind) {
            guard seen.insert(bot.id).inserted else { return }
            let items = projectThreads(projectId: projectId, botId: bot.id).map {
                ThreadSwitchItem(thread: $0, unreadCount: unreadCount(for: $0.id), isBusy: isThreadBusy($0.id))
            }
            result.append(ProjectMember(bot: bot, role: role, threads: items))
        }
        if let lead = bots.first(where: { $0.id == project.leadBotId }) { append(lead, .lead) }
        for bot in bots where bot.projectId == project.id { append(bot, .projectRole) }
        for id in project.memberBotIds {
            if let bot = bots.first(where: { $0.id == id }), bot.projectId == nil { append(bot, .invited) }
        }
        return result
    }

    /// 可邀请加入项目的长期角色（排除 lead、项目角色与已在受邀列表中的成员）
    public func inviteCandidates(for projectId: String) -> [Bot] {
        guard let project = project(id: projectId) else { return [] }
        return longTermBots.filter { $0.id != project.leadBotId && !project.memberBotIds.contains($0.id) }
    }

    /// 项目内开放话题（可限定成员，排除系统后台话题），默认话题置顶，其余按最近活跃倒序
    public func projectThreads(projectId: String, botId: String? = nil) -> [BotThread] {
        threads.filter { $0.isOpen && $0.projectId == projectId && !$0.isSystemBackground && (botId == nil || $0.botId == botId) }
            .sorted { lhs, rhs in
                if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
                return lhs.lastActiveAt != rhs.lastActiveAt ? lhs.lastActiveAt > rhs.lastActiveAt : lhs.id < rhs.id
            }
    }

    /// 点击项目时的默认落点：Lead 在本项目内的首选话题
    public func projectLandingThread(projectId: String) -> BotThread? {
        guard let project = project(id: projectId) else { return nil }
        return projectThreads(projectId: projectId, botId: project.leadBotId).first
    }

    /// 单一续聊目标：优先最近访问且仍属于该项目的开放话题，否则回退到 Lead 落点话题
    public func projectResumeThread(for projectId: String, lastVisitedThreadId: String?) -> BotThread? {
        if let id = lastVisitedThreadId?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
           let thread = thread(id: id), thread.isOpen, !thread.isSystemBackground,
           thread.projectId == projectId {
            return thread
        }
        return projectLandingThread(projectId: projectId)
    }

    /// 使用镜像记录的最近访问话题解析续聊目标
    public func projectResumeThread(for projectId: String) -> BotThread? {
        projectResumeThread(for: projectId, lastVisitedThreadId: lastVisitedThreadByProject[projectId])
    }

    /// 项目是否忙：仅活跃项目计入，任一项目话题有未完成任务或处于工作中 / 待处理
    public func isProjectBusy(projectId: String) -> Bool {
        project(id: projectId)?.status == .active && projectThreads(projectId: projectId).contains { isThreadBusy($0.id) }
    }

    /// 项目未读数：仅活跃项目的开放话题计入
    public func projectUnreadCount(projectId: String) -> Int {
        guard project(id: projectId)?.status == .active else { return 0 }
        return projectThreads(projectId: projectId).reduce(0) { $0 + unreadCount(for: $1.id) }
    }

    /// 看板卡片关联话题是否存在未读（用于进展卡片行未读圆点）
    public func hasUnread(for card: BoardCard, projectId: String) -> Bool {
        guard let threadId = projectThreadId(for: card, projectId: projectId) else { return false }
        return unreadCount(for: threadId) > 0
    }

    /// 项目概览摘要（Lead 名、成员数、进展计数、忙闲与未读）
    public func projectOverview(projectId: String) -> ProjectOverview? {
        guard let project = project(id: projectId) else { return nil }
        return ProjectOverview(
            project: project,
            leadName: bots.first { $0.id == project.leadBotId }?.name,
            memberCount: members(of: projectId).count,
            progress: projectProgressCounts(projectId: projectId),
            isBusy: isProjectBusy(projectId: projectId),
            unreadCount: projectUnreadCount(projectId: projectId),
            latestActivityText: latestActivityText(for: project)
        )
    }

    /// 项目列表第二行摘要：优先活跃话题的实时状态或最新消息，其次看板最高优先级卡片，最后项目目录
    private func latestActivityText(for project: Project) -> String? {
        let sorted = projectThreads(projectId: project.id).sorted { lhs, rhs in
            lhs.lastActiveAt != rhs.lastActiveAt ? lhs.lastActiveAt > rhs.lastActiveAt : lhs.id < rhs.id
        }
        // 1a. 阻塞或工作中（有进行中任务）的开放话题，取最近活跃的一条
        for thread in sorted {
            guard let bot = bots.first(where: { $0.id == thread.botId }) else { continue }
            let status = status(of: thread, bot: bot)
            let isActive = status.state == .blocked
                || (status.state == .working && earliestPendingByThread[thread.id] != nil)
            guard isActive else { continue }
            let preview = ConversationPreview.subtitle(for: bot, thread: thread, status: status, mirror: self)
            return Self.singleLine("\(bot.name)\(L("：", ": "))\(preview)")
        }
        // 1b. 否则按最近活跃倒序取第一条有可展示消息的开放话题
        for thread in sorted {
            guard let bot = bots.first(where: { $0.id == thread.botId }) else { continue }
            let preview = Self.singleLine(ConversationPreview.text(for: tasks(for: thread.id)))
            guard !preview.isEmpty else { continue }
            return Self.singleLine("\(bot.name)\(L("：", ": "))\(preview)")
        }
        // 2. 无对话消息时回退看板最高优先级卡片
        if let card = projectCards(projectId: project.id).first {
            return Self.singleLine("\(card.status.title)\(L("：", ": "))\(card.title)")
        }
        // 3. 既无消息也无看板卡片时展示项目目录
        if let dir = project.dir.map(Self.singleLine), !dir.isEmpty { return dir }
        return nil
    }

    /// 折叠换行符与连续空白为单行纯文本
    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// 项目看板卡片（受阻 → 进行中 → 待办 → 已完成，同状态保持服务端顺序）
    public func projectCards(projectId: String) -> [BoardCard] {
        (projectBoards[projectId]?.cards ?? []).enumerated().sorted { lhs, rhs in
            let l = lhs.element.status.progressRank, r = rhs.element.status.progressRank
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// 项目进展清单各状态计数（仅受阻 / 进行中）
    public func projectProgressCounts(projectId: String) -> ProjectProgressCounts {
        let cards = projectBoards[projectId]?.cards ?? []
        return ProjectProgressCounts(
            blocked: cards.filter { $0.status == .blocked }.count,
            doing: cards.filter { $0.status == .doing }.count
        )
    }

    /// 卡片对应的负责话题：优先卡片绑定话题，其次负责人当前在该项目内的开放话题
    public func projectThreadId(for card: BoardCard, projectId: String) -> String? {
        if let bound = card.threadId?.trimmingCharacters(in: .whitespacesAndNewlines), !bound.isEmpty,
           let thread = thread(id: bound), thread.isOpen, thread.projectId == projectId { return thread.id }
        guard card.ownerBotId != BoardCard.userActorId else { return nil }
        return projectThreads(projectId: projectId, botId: card.ownerBotId).first?.id
    }

    /// 新建项目可选 Lead 候选（长期角色优先，没有长期角色时退回全部 Bot）
    public var projectLeadCandidates: [Bot] { longTermBots.isEmpty ? bots : longTermBots }

    /// 新建项目默认 Lead：优先全局 Lead，其次第一位候选
    public var defaultProjectLeadId: String? {
        let candidates = projectLeadCandidates
        return candidates.first { $0.isLead }?.id ?? candidates.first?.id
    }
}
