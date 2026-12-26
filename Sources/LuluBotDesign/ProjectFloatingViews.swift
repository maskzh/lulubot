import LuluBotClient
import LuluBotCore
import SwiftUI

/// 紧凑单行进展清单（共享浮层内容）：状态点 + 标题 + 负责人，点击直切负责话题
public struct ProjectProgressListView: View {
    let mirror: EngineMirror
    let project: Project
    let onSelectThread: (String) -> Void

    public init(
        mirror: EngineMirror,
        project: Project,
        onSelectThread: @escaping (String) -> Void
    ) {
        self.mirror = mirror
        self.project = project
        self.onSelectThread = onSelectThread
    }

    public var body: some View {
        let cards = mirror.projectCards(for: project)
        Group {
            if cards.isEmpty {
                Text(L("还没有进展卡片", "No progress cards yet"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Spacing.xxl)
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.xxs) {
                        ForEach(cards) { card in
                            cardRow(card)
                        }
                    }
                    .padding(DS.Spacing.sm)
                }
            }
        }
    }

    private func cardRow(_ card: BoardCard) -> some View {
        let threadId = mirror.projectThreadId(for: card, in: project)
        let ownerName = mirror.bots.first { $0.id == card.ownerBotId }?.name
            ?? (card.ownerBotId == BoardCard.userActorId ? L("用户", "User") : card.ownerBotId)
        let shape = RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
        return Button {
            if let threadId { onSelectThread(threadId) }
        } label: {
            HStack(spacing: DS.Spacing.md) {
                ProjectCardStatusDot(status: card.status)
                Text(card.title)
                    .font(.subheadline)
                    .foregroundStyle(threadId == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .lineLimit(1)
                Spacer(minLength: DS.Spacing.sm)
                Text(ownerName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if threadId != nil {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, DS.Spacing.md)
            .padding(.vertical, DS.Spacing.sm)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(threadId == nil)
        .hoverRow(in: shape)
        .accessibilityLabel("\(ProjectCardStatusDisplay.title(for: card.status))，\(card.title)，\(ownerName)")
    }
}

/// 项目信息浮层内容（共享）：只读绑定目录、成员与邀请/移除、归档入口
public struct ProjectInfoView: View {
    let session: EngineSession
    let project: Project
    let onRequestArchive: () -> Void

    private var mirror: EngineMirror { session.mirror }

    public init(session: EngineSession, project: Project, onRequestArchive: @escaping () -> Void) {
        self.session = session
        self.project = project
        self.onRequestArchive = onRequestArchive
    }

    private var resolvedProject: Project {
        mirror.project(id: project.id) ?? project
    }

    public var body: some View {
        let project = resolvedProject
        let members = mirror.members(of: project)
        let candidates = mirror.inviteCandidates(for: project)
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Spacing.xxl) {
                infoSection(project)
                membersSection(project: project, members: members)
                if project.status == .active {
                    inviteSection(project: project, candidates: candidates)
                }
                archiveSection(project)
            }
            .padding(DS.Spacing.xxl)
        }
    }

    @ViewBuilder
    private func infoSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("项目信息", "Project Info"))
                .font(DS.Typography.sectionHeader)
                .foregroundStyle(.secondary)
            infoRow(L("项目名称", "Name"), value: project.name)
            infoRow(L("绑定目录", "Directory"), value: project.dir ?? L("未绑定目录", "No directory bound"))
            if let lead = mirror.bots.first(where: { $0.id == project.leadBotId }) {
                HStack(spacing: DS.Spacing.sm) {
                    Text(L("Lead", "Lead"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    BotAvatar(bot: lead, size: DS.Avatar.xs)
                    Text(lead.name)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
            }
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .lineLimit(3)
                .truncationMode(.middle)
        }
    }

    @ViewBuilder
    private func membersSection(project: Project, members: [ProjectMember]) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("成员", "Members"))
                .font(DS.Typography.sectionHeader)
                .foregroundStyle(.secondary)
            ForEach(members) { member in
                HStack(spacing: DS.Spacing.sm) {
                    BotAvatar(bot: member.bot, size: DS.Avatar.sm)
                    Text(member.bot.name)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    ProjectRoleBadge(role: member.role)
                    Spacer(minLength: DS.Spacing.sm)
                    if member.role == .invited, project.status == .active {
                        Button {
                            Task { _ = await session.removeProjectMember(projectId: project.id, botId: member.bot.id) }
                        } label: {
                            Image(systemName: "minus.circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverIconButton()
                        .accessibilityLabel(L("移除「\(member.bot.name)」", "Remove \(member.bot.name)"))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func inviteSection(project: Project, candidates: [Bot]) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("邀请长期角色", "Invite Long-term Bot"))
                .font(DS.Typography.sectionHeader)
                .foregroundStyle(.secondary)
            if candidates.isEmpty {
                Text(L("没有可邀请的长期角色", "No long-term bots to invite"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(candidates) { bot in
                    HStack(spacing: DS.Spacing.sm) {
                        BotAvatar(bot: bot, size: DS.Avatar.sm)
                        Text(bot.name)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: DS.Spacing.sm)
                        Button {
                            Task { _ = await session.inviteProjectMember(projectId: project.id, botId: bot.id) }
                        } label: {
                            Image(systemName: "plus.circle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .hoverIconButton()
                        .accessibilityLabel(L("邀请「\(bot.name)」", "Invite \(bot.name)"))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func archiveSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            switch project.status {
            case .active:
                Button(role: .destructive) {
                    onRequestArchive()
                } label: {
                    Label(L("归档项目", "Archive Project"), systemImage: "archivebox")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                Text(L("归档前会先预检运行中的话题与卡片，确认后才执行。", "Archiving first checks running topics and cards, then asks you to confirm."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .archiving:
                Label(L("项目正在归档", "Project is archiving"), systemImage: "archivebox")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .archived:
                Label(L("项目已归档，只读查看", "Project archived, read-only"), systemImage: "archivebox")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// 已归档项目只读列表（Mac 侧栏底部 popover 与 iOS 已归档入口共用）
public struct ArchivedProjectsView: View {
    let entries: [ArchivedProjectEntry]
    let onSelect: (ArchivedProjectEntry) -> Void

    public init(entries: [ArchivedProjectEntry], onSelect: @escaping (ArchivedProjectEntry) -> Void) {
        self.entries = entries
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("已归档项目", "Archived Projects"))
                .font(.headline)
                .foregroundStyle(.primary)
                .padding(.horizontal, DS.Popover.rowHorizontalPadding)
                .padding(.top, DS.Spacing.sm)
            if entries.isEmpty {
                Text(L("没有已归档项目", "No archived projects"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, DS.Popover.rowHorizontalPadding)
                    .padding(.vertical, DS.Spacing.lg)
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.xxs) {
                        ForEach(entries) { entry in
                            Button {
                                onSelect(entry)
                            } label: {
                                ProjectListRow(
                                    project: entry.project,
                                    subtitle: ProjectSubtitle.forArchived(entry),
                                    date: entry.project.archivedAt,
                                    isArchived: true
                                )
                                .padding(.horizontal, DS.Popover.rowHorizontalPadding)
                                .padding(.vertical, DS.Spacing.sm)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        }
                    }
                    .padding(DS.Spacing.sm)
                }
            }
        }
    }
}
