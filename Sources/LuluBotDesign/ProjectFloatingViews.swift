import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目进展清单（Mac 进展 popover 与 iOS 独立进展页共用）：
/// 原生分组列表按状态分组，单卡三层信息（标题 / 摘要 / 元信息），已完成默认折叠
public struct ProjectProgressListView: View {
    let mirror: EngineMirror
    let projectId: String
    let onSelectThread: (String) -> Void
    /// 已完成分组展开状态；nil 表示按是否有未完成卡片自动决定默认态
    @State private var doneExpanded: Bool?

    public init(mirror: EngineMirror, projectId: String, onSelectThread: @escaping (String) -> Void) {
        self.mirror = mirror
        self.projectId = projectId
        self.onSelectThread = onSelectThread
    }

    public var body: some View {
        let allCards = mirror.projectCards(projectId: projectId)
        if allCards.isEmpty {
            ContentUnavailableView(L("还没有进展卡片", "No progress cards yet"), systemImage: "chart.bar.doc.horizontal")
        } else {
            let hasUnfinished = allCards.contains { $0.status != .done }
            let doneCards = allCards.filter { $0.status == .done }
            List {
                ForEach([BoardCardStatus.blocked, .doing, .todo], id: \.self) { status in
                    let sectionCards = allCards.filter { $0.status == status }
                    if !sectionCards.isEmpty {
                        Section {
                            ForEach(sectionCards) { card in cardRow(card) }
                        } header: {
                            sectionHeader(status: status, count: sectionCards.count)
                        }
                    }
                }
                if !doneCards.isEmpty {
                    Section {
                        DisclosureGroup(isExpanded: doneExpandedBinding(hasUnfinished: hasUnfinished)) {
                            ForEach(doneCards) { card in cardRow(card) }
                        } label: {
                            HStack(spacing: DS.Spacing.sm) {
                                ProjectCardStatusDot(status: .done)
                                Text(L("已完成 · \(doneCards.count)", "Done · \(doneCards.count)"))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #else
            .listStyle(.inset)
            #endif
        }
    }

    /// 已完成分组展开绑定：未手动切换时，存在未完成卡片则折叠，全部已完成则展开
    private func doneExpandedBinding(hasUnfinished: Bool) -> Binding<Bool> {
        Binding(
            get: { doneExpanded ?? !hasUnfinished },
            set: { doneExpanded = $0 }
        )
    }

    private func sectionHeader(status: BoardCardStatus, count: Int) -> some View {
        HStack(spacing: DS.Spacing.sm) {
            ProjectCardStatusDot(status: status)
            Text("\(ProjectCardStatusDot.title(for: status)) · \(count)")
        }
        .font(.subheadline.weight(.semibold))
        .textCase(nil)
    }

    private func ownerName(for card: BoardCard) -> String {
        mirror.bots.first { $0.id == card.ownerBotId }?.name
            ?? (card.ownerBotId == BoardCard.userActorId ? L("用户", "User") : card.ownerBotId)
    }

    /// 单卡三层信息：标题行（未读圆点）、摘要行、底行元信息（负责人 / 时间 / 产物数与跳转箭头）
    private func cardRow(_ card: BoardCard) -> some View {
        let threadId = mirror.projectThreadId(for: card, projectId: projectId)
        let owner = mirror.bots.first { $0.id == card.ownerBotId }
        let name = ownerName(for: card)
        let hasUnread = mirror.hasUnread(for: card, projectId: projectId)
        return Button {
            if let threadId { onSelectThread(threadId) }
        } label: {
            VStack(alignment: .leading, spacing: DS.Spacing.xs) {
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                    Text(card.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(threadId == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if hasUnread {
                        Image(systemName: "circle.fill")
                            .font(.system(size: DS.Bubble.typingDotSize))
                            .foregroundStyle(BrandTheme.accent)
                            .accessibilityLabel(L("有未读消息", "Unread messages"))
                    }
                }
                if let summary = card.displaySummary {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                HStack(spacing: DS.Spacing.sm) {
                    if let owner {
                        BotAvatar(bot: owner, size: DS.Avatar.xs)
                    }
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let updatedAt = card.updatedAt {
                        Text(ChatTimeFormat.listStamp(updatedAt))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    if !card.artifacts.isEmpty {
                        Text(L("\(card.artifacts.count) 个产物", "\(card.artifacts.count) artifacts"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Spacer(minLength: DS.Spacing.sm)
                    if threadId != nil {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(.primary)
        .disabled(threadId == nil)
        .accessibilityLabel("\(ProjectCardStatusDot.title(for: card.status))，\(card.title)，\(name)")
    }
}

/// 项目信息浮层内容（共享）：原生分组表单展示绑定目录、成员与邀请 / 移除，归档预检 → 原生确认弹窗 → 确认归档
public struct ProjectInfoView: View {
    let session: EngineSession
    let projectId: String
    @State private var pendingArchive: ProjectResult?
    @State private var isPrechecking = false
    public init(session: EngineSession, projectId: String) {
        self.session = session; self.projectId = projectId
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

    private func inviteSection() -> some View {
        let candidates = mirror.inviteCandidates(for: projectId)
        return Section(L("邀请长期角色", "Invite Long-term Bot")) {
            if candidates.isEmpty {
                Text(L("没有可邀请的长期角色", "No long-term bots to invite"))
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
                        .accessibilityLabel(L("邀请「\(bot.name)」", "Invite \(bot.name)"))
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
                Text(L("归档前会先预检运行中的话题与卡片，确认后才执行。", "Archiving first checks running topics and cards, then asks you to confirm."))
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
