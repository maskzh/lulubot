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
    /// 是否存在等你确认的话题（侧栏项目图标橙点）
    public let hasWaitingConfirmation: Bool
    public let isBusy: Bool
    public let unreadCount: Int
    /// 列表第二行动态摘要（活跃话题状态/最新消息 → 项目目录）
    public let latestActivityText: String?
    public var id: String { project.id }
    public init(
        project: Project,
        leadName: String?,
        memberCount: Int,
        hasWaitingConfirmation: Bool = false,
        isBusy: Bool,
        unreadCount: Int,
        latestActivityText: String? = nil
    ) {
        self.project = project
        self.leadName = leadName
        self.memberCount = memberCount
        self.hasWaitingConfirmation = hasWaitingConfirmation
        self.isBusy = isBusy
        self.unreadCount = unreadCount
        self.latestActivityText = latestActivityText
    }
}

/// 项目主页话题行的实时状态等级（排序优先级：等你确认 > 工作中 > 空闲 > 已关闭）
public enum ProjectHomeRowStatus: Int, Comparable, Equatable, Sendable {
    case waitingConfirmation = 0
    case working = 1
    case idle = 2
    case closed = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 项目主页话题行模型（开放话题行与已关闭话题行共用）
public struct ProjectHomeRow: Identifiable, Equatable, Sendable {
    public let thread: BotThread
    /// 负责成员
    public let bot: Bot?
    /// 派单发起方（为空表示用户话题，或发起方即负责成员）
    public let dispatcher: Bot?
    public let statusLevel: ProjectHomeRowStatus
    /// 实时状态文案：等你确认 / 工作中 / 空闲 / 已完成
    public let statusText: String
    /// 第二行前缀：成员名，或「派单方 → 成员」
    public let prefixText: String
    /// 最新消息摘要
    public let summary: String
    public let unreadCount: Int
    public let isClosed: Bool
    public let lastActiveAt: Date
    public var id: String { thread.id }

    public init(
        thread: BotThread,
        bot: Bot?,
        dispatcher: Bot?,
        statusLevel: ProjectHomeRowStatus,
        statusText: String,
        prefixText: String,
        summary: String,
        unreadCount: Int,
        isClosed: Bool,
        lastActiveAt: Date
    ) {
        self.thread = thread
        self.bot = bot
        self.dispatcher = dispatcher
        self.statusLevel = statusLevel
        self.statusText = statusText
        self.prefixText = prefixText
        self.summary = summary
        self.unreadCount = unreadCount
        self.isClosed = isClosed
        self.lastActiveAt = lastActiveAt
    }

    /// 第二行正文：等你确认 / 工作中 / 已关闭显示实时状态，空闲显示最新消息摘要（无消息回退话题标题）
    public var detailText: String {
        if isClosed || statusLevel == .waitingConfirmation || statusLevel == .working {
            return statusText
        }
        return summary.isEmpty ? thread.title : summary
    }

    /// 第二行完整展示文案（前缀 + 正文）
    public var previewText: String { "\(prefixText)\(L("：", ": "))\(detailText)" }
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

    /// 项目主页开放话题行：平铺全部未关闭有消息话题，按「等你确认 > 工作中 > 最近活跃」排序
    public func projectHomeRows(projectId: String) -> [ProjectHomeRow] {
        let rows = projectThreads(projectId: projectId)
            .filter { !tasks(for: $0.id).isEmpty }
            .map { makeProjectHomeRow(thread: $0, isClosed: false) }
        return rows.sorted { lhs, rhs in
            if lhs.statusLevel != rhs.statusLevel { return lhs.statusLevel < rhs.statusLevel }
            if lhs.lastActiveAt != rhs.lastActiveAt { return lhs.lastActiveAt > rhs.lastActiveAt }
            return lhs.id < rhs.id
        }
    }

    /// 项目主页「已完成」分组行（按服务端分页顺序展示）
    public func closedProjectRows(projectId: String) -> [ProjectHomeRow] {
        (closedThreadsByProject[projectId] ?? []).map { makeProjectHomeRow(thread: $0, isClosed: true) }
    }

    /// 已关闭话题下一页游标（nil 表示没有更多）
    public func closedNextCursor(projectId: String) -> String? {
        closedNextCursorByProject[projectId]
    }

    /// 项目是否已拉取过已关闭话题首页
    public func hasLoadedClosedThreads(projectId: String) -> Bool {
        loadedClosedProjects.contains(projectId)
    }

    /// 构造单条项目主页话题行
    private func makeProjectHomeRow(thread: BotThread, isClosed: Bool) -> ProjectHomeRow {
        let bot = bots.first { $0.id == thread.botId }
        let dispatcherId = thread.dispatchedByBotId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dispatcher: Bot? = if !dispatcherId.isEmpty, dispatcherId != thread.botId {
            bots.first { $0.id == dispatcherId }
        } else {
            nil
        }
        let ownerName = bot?.name ?? thread.botId
        let prefix = dispatcher.map { "\($0.name) → \(ownerName)" } ?? ownerName
        let summary = ConversationPreview.text(for: tasks(for: thread.id), fallback: "")
        if isClosed {
            return ProjectHomeRow(
                thread: thread,
                bot: bot,
                dispatcher: dispatcher,
                statusLevel: .closed,
                statusText: L("已完成", "Completed"),
                prefixText: prefix,
                summary: summary,
                unreadCount: 0,
                isClosed: true,
                lastActiveAt: thread.lastActiveAt
            )
        }
        let status = status(of: thread, bot: bot)
        let waitingSurfaces = !pendingBlockingSurfaces(forThread: thread.id).isEmpty
        let level: ProjectHomeRowStatus
        let statusText: String
        if status.state == .blocked || waitingSurfaces {
            level = .waitingConfirmation
            statusText = L("等你确认", "Needs Input")
        } else if status.state == .working || status.state == .running || earliestPendingByThread[thread.id] != nil {
            level = .working
            statusText = L("工作中", "Working")
        } else {
            level = .idle
            statusText = L("空闲", "Idle")
        }
        return ProjectHomeRow(
            thread: thread,
            bot: bot,
            dispatcher: dispatcher,
            statusLevel: level,
            statusText: statusText,
            prefixText: prefix,
            summary: summary,
            unreadCount: unreadCount(for: thread.id),
            isClosed: false,
            lastActiveAt: thread.lastActiveAt
        )
    }

    /// 项目是否忙：仅活跃项目计入，任一项目话题有未完成任务或处于工作中 / 待处理
    public func isProjectBusy(projectId: String) -> Bool {
        project(id: projectId)?.status == .active && projectThreads(projectId: projectId).contains { isThreadBusy($0.id) }
    }

    /// 项目是否存在等你确认的话题（侧栏项目图标橙点）
    public func hasWaitingConfirmation(projectId: String) -> Bool {
        guard project(id: projectId)?.status == .active else { return false }
        return projectThreads(projectId: projectId).contains { isWaitingForUser(threadId: $0.id) }
    }

    /// 项目未读数：仅活跃项目的开放话题计入
    public func projectUnreadCount(projectId: String) -> Int {
        guard project(id: projectId)?.status == .active else { return 0 }
        return projectThreads(projectId: projectId).reduce(0) { $0 + unreadCount(for: $1.id) }
    }

    /// 项目概览摘要（Lead 名、成员数、等你确认、忙闲与未读）
    public func projectOverview(projectId: String) -> ProjectOverview? {
        guard let project = project(id: projectId) else { return nil }
        return ProjectOverview(
            project: project,
            leadName: bots.first { $0.id == project.leadBotId }?.name,
            memberCount: members(of: projectId).count,
            hasWaitingConfirmation: hasWaitingConfirmation(projectId: projectId),
            isBusy: isProjectBusy(projectId: projectId),
            unreadCount: projectUnreadCount(projectId: projectId),
            latestActivityText: latestActivityText(for: project)
        )
    }

    /// 项目列表第二行摘要：优先活跃话题的实时状态或最新消息，最后项目目录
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
        // 2. 无对话消息时展示项目目录
        if let dir = project.dir.map(Self.singleLine), !dir.isEmpty { return dir }
        return nil
    }

    /// 折叠换行符与连续空白为单行纯文本
    private static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// 新建项目可选 Lead 候选（长期角色优先，没有长期角色时退回全部 Bot）
    public var projectLeadCandidates: [Bot] { longTermBots.isEmpty ? bots : longTermBots }

    /// 新建项目默认 Lead：优先全局 Lead，其次第一位候选
    public var defaultProjectLeadId: String? {
        let candidates = projectLeadCandidates
        return candidates.first { $0.isLead }?.id ?? candidates.first?.id
    }
}
