import LuluBotClient
import LuluBotCore
import SwiftUI
/// 紧凑单行进展清单（共享浮层内容）：状态点 + 标题 + 负责人，点击直切负责话题
public struct ProjectProgressListView: View {
    let mirror: EngineMirror
    let projectId: String
    let onSelectThread: (String) -> Void
    public init(mirror: EngineMirror, projectId: String, onSelectThread: @escaping (String) -> Void) {
        self.mirror = mirror; self.projectId = projectId; self.onSelectThread = onSelectThread
    }
    public var body: some View {
        let cards = mirror.projectCards(projectId: projectId)
        if cards.isEmpty {
            Text(L("还没有进展卡片", "No progress cards yet")).font(.subheadline).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(DS.Spacing.xxl)
        } else {
            ScrollView {
                VStack(spacing: DS.Spacing.xxs) { ForEach(cards) { cardRow($0) } }.padding(DS.Spacing.sm)
            }
        }
    }
    private func cardRow(_ card: BoardCard) -> some View {
        let threadId = mirror.projectThreadId(for: card, projectId: projectId)
        let ownerName = mirror.bots.first { $0.id == card.ownerBotId }?.name
            ?? (card.ownerBotId == BoardCard.userActorId ? L("用户", "User") : card.ownerBotId)
        let shape = RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous)
        return Button {
            if let threadId { onSelectThread(threadId) }
        } label: {
            HStack(spacing: DS.Spacing.md) {
                ProjectCardStatusDot(status: card.status)
                Text(card.title).font(.subheadline)
                    .foregroundStyle(threadId == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary)).lineLimit(1)
                Spacer(minLength: DS.Spacing.sm)
                Text(ownerName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if threadId != nil {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, DS.Spacing.md).padding(.vertical, DS.Spacing.sm).contentShape(shape)
        }
        .buttonStyle(.plain).disabled(threadId == nil).hoverRow(in: shape)
        .accessibilityLabel("\(ProjectCardStatusDot.title(for: card.status))，\(card.title)，\(ownerName)")
    }
}
/// 项目信息浮层内容（共享）：只读绑定目录、成员与邀请 / 移除、归档预检 → 原生确认弹窗 → 确认归档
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
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Spacing.xxl) {
                        infoSection(project)
                        membersSection(project)
                        if project.status == .active { inviteSection() }
                        archiveSection(project)
                    }
                    .padding(DS.Spacing.xxl)
                }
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
    private func infoSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            sectionTitle(L("项目信息", "Project Info"))
            infoRow(L("项目名称", "Name"), value: project.name)
            infoRow(L("绑定目录", "Directory"), value: project.dir ?? L("未绑定目录", "No directory bound"))
            if let lead = mirror.bots.first(where: { $0.id == project.leadBotId }) {
                HStack(spacing: DS.Spacing.sm) {
                    Text("Lead").font(.caption).foregroundStyle(.secondary)
                    BotAvatar(bot: lead, size: DS.Avatar.xs)
                    Text(lead.name).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                }
            }
        }
    }
    private func sectionTitle(_ title: String) -> some View { Text(title).font(DS.Typography.sectionHeader).foregroundStyle(.secondary) }
    private func infoRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline).foregroundStyle(.primary).textSelection(.enabled).lineLimit(3).truncationMode(.middle)
        }
    }
    private func membersSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            sectionTitle(L("成员", "Members"))
            ForEach(mirror.members(of: projectId)) { member in
                HStack(spacing: DS.Spacing.sm) {
                    BotAvatar(bot: member.bot, size: DS.Avatar.sm)
                    Text(member.bot.name).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                    ProjectRoleBadge(role: member.role)
                    Spacer(minLength: DS.Spacing.sm)
                    if member.role == .invited, project.status == .active {
                        iconButton("minus.circle", label: L("移除「\(member.bot.name)」", "Remove \(member.bot.name)")) {
                            Task { _ = await session.removeProjectMember(projectId: projectId, botId: member.bot.id) }
                        }
                    }
                }
            }
        }
    }
    private func inviteSection() -> some View {
        let candidates = mirror.inviteCandidates(for: projectId)
        return VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            sectionTitle(L("邀请长期角色", "Invite Long-term Bot"))
            if candidates.isEmpty {
                Text(L("没有可邀请的长期角色", "No long-term bots to invite")).font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(candidates) { bot in
                    HStack(spacing: DS.Spacing.sm) {
                        BotAvatar(bot: bot, size: DS.Avatar.sm)
                        Text(bot.name).font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                        Spacer(minLength: DS.Spacing.sm)
                        iconButton("plus.circle", label: L("邀请「\(bot.name)」", "Invite \(bot.name)")) {
                            Task { _ = await session.inviteProjectMember(projectId: projectId, botId: bot.id) }
                        }
                    }
                }
            }
        }
    }
    private func iconButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(width: DS.Control.smallIconButtonSize, height: DS.Control.smallIconButtonSize).contentShape(Circle())
        }.buttonStyle(.plain).hoverIconButton().accessibilityLabel(label)
    }
    @ViewBuilder
    private func archiveSection(_ project: Project) -> some View {
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            switch project.status {
            case .active:
                archiveButton(title: L("归档项目", "Archive Project"), symbol: "archivebox")
                Text(L("归档前会先预检运行中的话题与卡片，确认后才执行。", "Archiving first checks running topics and cards, then asks you to confirm."))
                    .font(.caption).foregroundStyle(.secondary)
            case .archiving:
                Label(L("项目正在归档", "Project is archiving"), systemImage: "archivebox").font(.subheadline).foregroundStyle(.secondary)
                archiveButton(title: L("重试归档", "Retry Archive"), symbol: "arrow.clockwise")
            case .archived:
                Label(L("项目已归档", "Project archived"), systemImage: "archivebox").font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
    private func archiveButton(title: String, symbol: String) -> some View {
        Button(role: .destructive) {
            requestArchive()
        } label: {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.red).disabled(isPrechecking)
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
        VStack(alignment: .leading, spacing: DS.Spacing.sm) {
            Text(L("已归档项目", "Archived Projects"))
                .font(.headline).foregroundStyle(.primary)
                .padding(.horizontal, DS.Popover.rowHorizontalPadding).padding(.top, DS.Spacing.sm)
            if items.isEmpty {
                Text(L("没有已归档项目", "No archived projects"))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .padding(.horizontal, DS.Popover.rowHorizontalPadding).padding(.vertical, DS.Spacing.lg)
            } else {
                ScrollView {
                    VStack(spacing: DS.Spacing.xxs) {
                        ForEach(items, id: \.id) { item in
                            Button { onSelect(item) } label: {
                                ProjectListRow(
                                    project: item.project,
                                    subtitle: ProjectSubtitle.forArchived(overview: item.overview, serverName: serverName(item)),
                                    date: item.project.archivedAt,
                                    isArchived: true
                                )
                                .padding(.horizontal, DS.Popover.rowHorizontalPadding).padding(.vertical, DS.Spacing.sm)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).hoverRow(in: RoundedRectangle(cornerRadius: DS.Radius.sm, style: .continuous))
                        }
                    }
                    .padding(DS.Spacing.sm)
                }
            }
        }
    }
}
