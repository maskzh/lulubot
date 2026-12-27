import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目信息（共享）：原生分组表单展示绑定目录、成员（每人可发起新话题）、邀请 / 移除、「已完成」话题与归档预检 → 原生确认弹窗 → 确认归档
public struct ProjectInfoView: View {
    let session: EngineSession
    let projectId: String
    /// 点击成员行「新话题」时回调：调用方据此进入该成员的懒创建草稿话题
    let onNewTopic: ((Bot) -> Void)?
    /// 点击「已完成」话题行时回调：调用方据此关闭浮层并进入对应话题聊天页
    let onOpenThread: ((BotThread) -> Void)?
    @State private var pendingArchive: ProjectResult?
    @State private var isPrechecking = false
    /// 「已完成」分组是否展开（展开时按游标分页拉取已关闭话题）
    @State private var completedExpanded = false

    public init(
        session: EngineSession,
        projectId: String,
        onNewTopic: ((Bot) -> Void)? = nil,
        onOpenThread: ((BotThread) -> Void)? = nil
    ) {
        self.session = session
        self.projectId = projectId
        self.onNewTopic = onNewTopic
        self.onOpenThread = onOpenThread
    }

    private var mirror: EngineMirror { session.mirror }

    public var body: some View {
        Group {
            if let project = mirror.project(id: projectId) {
                infoForm(project)
            }
        }
        .alert(
            pendingArchive.map { ProjectArchivePrompt.title(for: $0.project) } ?? L("归档项目？", "Archive Project?"),
            isPresented: Binding(get: { pendingArchive != nil }, set: { if !$0 { pendingArchive = nil } }),
            presenting: pendingArchive
        ) { result in
            Button(ProjectArchivePrompt.confirmTitle, role: .destructive) {
                pendingArchive = nil
                Task { @MainActor in _ = await session.confirmArchiveProject(projectId: result.project.id) }
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingArchive = nil }
        } message: { Text(ProjectArchivePrompt.message(for: $0)) }
    }

    /// 绑定本视图所属 EngineSession 做预检，确认时仍发往同一服务器，避免跨服串发
    private func requestArchive() {
        guard !isPrechecking else { return }
        isPrechecking = true
        Task { @MainActor in
            defer { isPrechecking = false }
            guard let result = await session.precheckArchiveProject(projectId: projectId), !result.archived else { return }
            pendingArchive = result
        }
    }

    /// 原生分组表单：信息、成员、邀请与归档统一走系统 Section 与行样式
    private func infoForm(_ project: Project) -> some View {
        Form {
            Section(L("项目信息", "Project Info")) {
                LabeledContent(L("项目名称", "Name")) {
                    Text(project.name)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                LabeledContent(L("绑定目录", "Directory")) {
                    Text(project.dir ?? L("未绑定目录", "No directory bound"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }
            membersSection(project)
            if project.status == .active {
                inviteSection()
            }
            completedSection(project)
            archiveSection(project)
        }
        #if os(macOS)
        .formStyle(.grouped)
        #endif
    }

    @ViewBuilder
    private func membersSection(_ project: Project) -> some View {
        let members = mirror.members(of: projectId)
        Section(L("成员", "Members")) {
            if members.isEmpty {
                Text(L("暂无成员", "No members"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(members) { member in
                    HStack(spacing: DS.Spacing.sm) {
                        BotAvatar(bot: member.bot, size: DS.Avatar.sm)
                        Text(member.bot.name)
                            .lineLimit(1)
                        Spacer(minLength: DS.Spacing.sm)
                        ProjectRoleBadge(role: member.role)
                        if project.status == .active, let onNewTopic {
                            Button {
                                onNewTopic(member.bot)
                            } label: {
                                Label(L("新话题", "New Topic"), systemImage: "plus.bubble")
                                    .labelStyle(.titleAndIcon)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(BrandTheme.accent)
                                    .fixedSize()
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(L("为「\(member.bot.name)」新建话题", "New topic for \(member.bot.name)"))
                        }
                        if member.role == .invited, project.status == .active {
                            Button {
                                Task { _ = await session.removeProjectMember(projectId: projectId, botId: member.bot.id) }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .tint(.secondary)
                            .accessibilityLabel(L("移除「\(member.bot.name)」", "Remove \(member.bot.name)"))
                        }
                    }
                }
            }
        }
    }

    /// 「已完成」话题分组：折叠态按需展开，展开时按游标分页加载，支持进入话题与重新打开
    @ViewBuilder
    private func completedSection(_ project: Project) -> some View {
        let closedRows = mirror.closedProjectRows(projectId: projectId)
        let isLoading = session.loadingClosedThreads.contains(projectId)
        let hasMore = mirror.closedNextCursor(projectId: projectId) != nil
        let isActive = project.status == .active
        Section {
            DisclosureGroup(isExpanded: $completedExpanded) {
                ForEach(closedRows) { row in
                    completedRow(row, isActive: isActive)
                }
                if isLoading {
                    HStack(spacing: DS.Spacing.sm) {
                        ProgressView().controlSize(.small)
                        Text(L("加载中", "Loading")).foregroundStyle(.secondary)
                    }
                } else if closedRows.isEmpty && mirror.hasLoadedClosedThreads(projectId: projectId) {
                    Text(L("没有已完成的话题", "No completed topics"))
                        .foregroundStyle(.secondary)
                }
                if hasMore && !isLoading {
                    Button {
                        Task { @MainActor in
                            await session.loadClosedThreads(projectId: projectId, reset: false)
                        }
                    } label: {
                        Text(L("加载更多", "Load More"))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
            } label: {
                Text(L("已完成", "Completed"))
            }
            .onChange(of: completedExpanded) { _, expanded in
                guard expanded else { return }
                Task { @MainActor in
                    await session.loadClosedThreads(projectId: projectId, reset: true)
                }
            }
        }
    }

    @ViewBuilder
    private func completedRow(_ row: ProjectHomeRow, isActive: Bool) -> some View {
        let canReopen = isActive && !row.thread.isDefault && !row.thread.isSystemBackground
        let rowContent = ProjectThreadRow(row: row)
            .contentShape(Rectangle())
        Group {
            if let onOpenThread {
                Button {
                    onOpenThread(row.thread)
                } label: {
                    rowContent
                }
                .buttonStyle(.plain)
                .tint(.primary)
            } else {
                rowContent
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if canReopen {
                Button {
                    Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                } label: {
                    Label(L("重新打开", "Reopen"), systemImage: "arrow.uturn.backward")
                }
                .tint(.gray)
            }
        }
        .nativeContextActions {
            var elements: [MenuElement] = []
            if canReopen {
                elements.append(.action(title: L("重新打开", "Reopen"), icon: .systemImage("arrow.uturn.backward")) {
                    Task { @MainActor in _ = await session.reopenThread(threadId: row.thread.id) }
                })
            }
            return MenuModel(elements: elements)
        }
    }

    private func inviteSection() -> some View {
        let candidates = mirror.inviteCandidates(for: projectId)
        return Section(L("添加成员", "Add Members")) {
            if candidates.isEmpty {
                Text(L("没有可添加的成员", "No members to add"))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(candidates) { bot in
                    HStack(spacing: DS.Spacing.sm) {
                        BotAvatar(bot: bot, size: DS.Avatar.sm)
                        Text(bot.name)
                            .lineLimit(1)
                        Spacer(minLength: DS.Spacing.sm)
                        Button {
                            Task { _ = await session.inviteProjectMember(projectId: projectId, botId: bot.id) }
                        } label: {
                            Image(systemName: "plus.circle")
                        }
                        .buttonStyle(.borderless)
                        .tint(BrandTheme.accent)
                        .accessibilityLabel(L("添加「\(bot.name)」", "Add \(bot.name)"))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func archiveSection(_ project: Project) -> some View {
        switch project.status {
        case .active:
            Section {
                Button { requestArchive() } label: {
                    Label(L("归档项目", "Archive Project"), systemImage: "archivebox")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .tint(.orange)
                .disabled(isPrechecking)
            } footer: {
                Text(L("归档前会先预检运行中的话题，确认后才执行。", "Archiving first checks running topics, then asks you to confirm."))
            }
        case .archiving:
            Section {
                Label(L("项目正在归档", "Project is archiving"), systemImage: "archivebox")
                    .foregroundStyle(.secondary)
                Button { requestArchive() } label: {
                    Label(L("重试归档", "Retry Archive"), systemImage: "arrow.clockwise")
                        .foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .tint(.orange)
                .disabled(isPrechecking)
            }
        case .archived:
            Section {
                Label(L("项目已归档", "Project archived"), systemImage: "archivebox")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 已归档项目只读列表（Mac 侧栏底部 popover 与 iOS 已归档入口共用）
public struct ArchivedProjectsView<Models: ServerConversationModels>: View {
    let items: [ServerProjectItem<Models>]
    let serverName: (ServerProjectItem<Models>) -> String?
    let onSelect: (ServerProjectItem<Models>) -> Void
    public init(
        items: [ServerProjectItem<Models>],
        serverName: @escaping (ServerProjectItem<Models>) -> String?,
        onSelect: @escaping (ServerProjectItem<Models>) -> Void
    ) {
        self.items = items; self.serverName = serverName; self.onSelect = onSelect
    }
    public var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("已归档项目", "Archived Projects"))
                .font(.headline).foregroundStyle(.primary)
                .padding(.horizontal, DS.Popover.rowHorizontalPadding).padding(.top, DS.Spacing.sm)
            archivedList
        }
        #else
        archivedList
        #endif
    }

    private var archivedList: some View {
        Group {
            if items.isEmpty {
                ContentUnavailableView(L("没有已归档项目", "No archived projects"), systemImage: "archivebox")
            } else {
                List {
                    ForEach(items, id: \.id) { item in
                        Button { onSelect(item) } label: {
                            archivedRow(item)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .tint(.primary)
                    }
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
            }
        }
    }

    private func archivedRow(_ item: ServerProjectItem<Models>) -> some View {
        ProjectListRow(
            project: item.project,
            subtitle: ProjectSubtitle.forArchived(overview: item.overview, serverName: serverName(item)),
            secondarySubtitle: ProjectSubtitle.secondaryForArchived(item.overview),
            date: item.project.archivedAt,
            isArchived: true
        )
    }
}
