import LuluBotClient
import LuluBotCore
import SwiftUI

/// 项目信息（共享）：原生分组表单展示项目信息、成员（头像、名称、角色徽标与移除）、添加成员与归档预检 → 原生确认弹窗 → 确认归档；项目可二次确认后完整删除（未归档的先停止运行中的会话）
public struct ProjectInfoView: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: ((String) -> Void)?
    /// 项目删除成功后的回调（宿主据此关闭信息页）
    let onDeleted: (() -> Void)?
    @State private var pendingArchive: ProjectResult?
    @State private var isConfirmingDelete = false
    @State private var isDeleting = false
    @State private var isPrechecking = false
    /// 添加成员列表是否展开（默认折叠）
    @State private var isAddMembersExpanded = false
    /// 待确认的新负责人（活跃项目成员行触发）
    @State private var pendingLeadChange: ProjectMember?
    /// 项目目录路径为保持一行允许缩小到的最小字号比例
    private static let directoryMinimumScale: CGFloat = 0.6

    public init(
        session: EngineSession,
        projectId: String,
        onOpenThread: ((String) -> Void)? = nil,
        onDeleted: (() -> Void)? = nil
    ) {
        self.session = session
        self.projectId = projectId
        self.onOpenThread = onOpenThread
        self.onDeleted = onDeleted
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
        .alert(
            L("删除项目？", "Delete Project?"),
            isPresented: $isConfirmingDelete
        ) {
            Button(L("删除", "Delete"), role: .destructive) { deleteProject() }
            Button(L("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(L("项目的会话、看板、项目角色与记忆将被永久删除，无法恢复；项目绑定的本地目录不受影响。", "The project's sessions, board, roles and memory will be permanently deleted. The bound local folder is not affected."))
        }
        .alert(
            L("更换负责人？", "Change Lead?"),
            isPresented: Binding(get: { pendingLeadChange != nil }, set: { if !$0 { pendingLeadChange = nil } }),
            presenting: pendingLeadChange
        ) { member in
            Button(L("确认", "Confirm")) {
                let botId = member.bot.id
                pendingLeadChange = nil
                Task { @MainActor in _ = await session.updateProject(projectId: projectId, leadBotId: botId) }
            }
            Button(L("取消", "Cancel"), role: .cancel) { pendingLeadChange = nil }
        } message: { member in
            Text(L("将「\(member.bot.name)」设为项目负责人，原负责人将不再担任负责人。", "Make \(member.bot.name) the project Lead."))
        }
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

    /// 项目删除入口：独立分组，紧跟在归档分组下方；未归档项目删除时会先停止运行中的会话
    private func deleteSection(_ project: Project) -> some View {
        Section {
            Button(role: .destructive) { isConfirmingDelete = true } label: {
                Label(L("删除项目", "Delete Project"), systemImage: "trash")
                    .foregroundStyle(DS.StatusColor.destructive)
            }
            .buttonStyle(.plain)
            .tint(DS.StatusColor.destructive)
            .disabled(isDeleting)
        } footer: {
            if project.status != .archived {
                Text(L("未归档的项目删除时，运行中的会话会被立即停止。", "Running sessions are stopped immediately when deleting a project that is not archived."))
            }
        }
    }

    private func deleteProject() {
        guard !isDeleting else { return }
        isDeleting = true
        Task { @MainActor in
            defer { isDeleting = false }
            if await session.deleteProject(projectId: projectId) { onDeleted?() }
        }
    }

    /// 原生分组表单：信息、成员、邀请与归档统一走系统 Section 与行样式
    private func infoForm(_ project: Project) -> some View {
        Form {
            Section(L("项目信息", "Project Info")) {
                DetailEditableTextRow(
                    label: L("名称", "Name"),
                    placeholder: L("项目名称", "Project Name"),
                    value: project.name,
                    isEditable: project.status == .active
                ) { newName in
                    await session.updateProject(projectId: project.id, name: newName) != nil
                }
                .id(project.id)
                LabeledContent(L("目录", "Directory")) {
                    Text(project.dir ?? L("未绑定目录", "No directory bound"))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        // 路径固定一行：先缩小字号，仍放不下再中间截断，避免在斜杠处断成两行
                        .lineLimit(1)
                        .minimumScaleFactor(Self.directoryMinimumScale)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        #if os(macOS)
                        .help(project.dir ?? "")
                        #endif
                }
            }
            membersSection(project)
            ProjectScheduleSectionView(session: session, project: project, onOpenThread: onOpenThread)
            archiveSection(project)
            deleteSection(project)
        }
        #if os(macOS)
        .formStyle(.grouped)
        #else
        .scrollDismissesKeyboard(.interactively)
        #endif
        .onChange(of: projectId) { _, _ in isAddMembersExpanded = false }
    }

    @ViewBuilder
    private func membersSection(_ project: Project) -> some View {
        let members = mirror.members(of: projectId)
        let candidates = mirror.inviteCandidates(for: projectId)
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
                        RoleBadge(title: RoleBadge.projectTitle(for: member.role), kind: member.role == .lead ? .lead : .member)
                        if project.status == .active, member.role != .lead {
                            Button {
                                pendingLeadChange = member
                            } label: {
                                Image(systemName: "star")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .tint(.secondary)
                            .accessibilityLabel(L("将「\(member.bot.name)」设为负责人", "Make \(member.bot.name) Lead"))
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
            if project.status == .active {
                Button {
                    isAddMembersExpanded.toggle()
                } label: {
                    HStack(spacing: DS.Spacing.sm) {
                        Text(L("添加成员", "Add Members"))
                            .foregroundStyle(.primary)
                        Spacer(minLength: DS.Spacing.sm)
                        Text("\(candidates.count)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(isAddMembersExpanded ? 90 : 0))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if isAddMembersExpanded {
                    inviteSectionContent(candidates)
                }
            }
        }
    }

    @ViewBuilder
    private func inviteSectionContent(_ candidates: [Bot]) -> some View {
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

    @ViewBuilder
    private func archiveSection(_ project: Project) -> some View {
        switch project.status {
        case .active:
            Section {
                Button { requestArchive() } label: {
                    Label(L("归档项目", "Archive Project"), systemImage: "archivebox")
                        .foregroundStyle(DS.StatusColor.warning)
                }
                .buttonStyle(.plain)
                .tint(DS.StatusColor.warning)
                .disabled(isPrechecking)
            } footer: {
                Text(L("归档前会先预检运行中的会话，确认后才执行。", "Archiving first checks running sessions, then asks you to confirm."))
            }
        case .archiving:
            Section {
                Label(L("项目正在归档", "Project is archiving"), systemImage: "archivebox")
                    .foregroundStyle(.secondary)
                Button { requestArchive() } label: {
                    Label(L("重试归档", "Retry Archive"), systemImage: "arrow.clockwise")
                        .foregroundStyle(DS.StatusColor.warning)
                }
                .buttonStyle(.plain)
                .tint(DS.StatusColor.warning)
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
