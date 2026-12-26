import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 顶栏项目标题胶囊：项目名 +「成员 · 话题 ▾」，点击拉起成员与话题底部 sheet
struct ProjectHeaderCapsuleView: View {
    let mirror: EngineMirror
    let project: Project
    let target: ChatTarget
    let onOpenMembers: () -> Void

    var body: some View {
        let liveProject = mirror.project(id: project.id) ?? project
        let liveTarget = mirror.target(for: target.thread.id) ?? target
        Button(action: onOpenMembers) {
            ProjectHeaderCapsule(
                project: liveProject,
                bot: liveTarget.bot,
                thread: liveTarget.thread,
                isReadOnly: liveProject.status == .archived,
                showsMembersAffordance: false
            )
            .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
            .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
            .frame(height: DS.Control.capsuleHeight)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .buttonStyle(.plain)
    }
}

/// iOS 项目成员与话题底部 sheet（共享内容包在原生导航栏内）
struct ProjectMemberTopicsSheet: View {
    let mirror: EngineMirror
    let project: Project
    let currentThreadId: String?
    let onSelectThread: (String) -> Void
    let onOpenDefault: (Bot) -> Void
    let onNewTopic: (Bot) -> Void

    var body: some View {
        NavigationStack {
            ProjectMemberTopicsView(
                mirror: mirror,
                project: project,
                currentThreadId: currentThreadId,
                isReadOnly: project.status == .archived,
                onSelectThread: onSelectThread,
                onOpenDefault: onOpenDefault,
                onNewTopic: onNewTopic
            )
            .navigationTitle(L("成员与话题", "Members & Topics"))
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// iOS 项目进展清单底部 sheet（紧凑单行清单）
struct ProjectProgressSheet: View {
    let mirror: EngineMirror
    let project: Project
    let onSelectThread: (String) -> Void

    var body: some View {
        NavigationStack {
            ProjectProgressListView(mirror: mirror, project: project, onSelectThread: onSelectThread)
                .navigationTitle(L("进展", "Progress"))
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// iOS 项目信息 sheet：只读目录、成员邀请 / 移除与归档入口；归档确认使用原生居中 `.alert`
struct ProjectInfoSheet: View {
    let session: EngineSession
    let project: Project
    let onClose: () -> Void

    @State private var pendingArchive: ProjectArchivePrecheck?

    var body: some View {
        NavigationStack {
            ProjectInfoView(session: session, project: project) {
                Task { @MainActor in
                    guard let precheck = await session.precheckArchiveProject(projectId: project.id) else { return }
                    guard !precheck.archived else { return }
                    pendingArchive = precheck
                }
            }
            .navigationTitle(L("项目信息", "Project Info"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("完成", "Done")) { onClose() }
                        .tint(.primary)
                }
            }
            .alert(
                pendingArchive.map { ProjectArchivePrompt.title(for: $0.project) } ?? L("归档项目？", "Archive Project?"),
                isPresented: Binding(
                    get: { pendingArchive != nil },
                    set: { if !$0 { pendingArchive = nil } }
                ),
                presenting: pendingArchive
            ) { precheck in
                Button(ProjectArchivePrompt.confirmTitle, role: .destructive) {
                    pendingArchive = nil
                    Task { @MainActor in
                        _ = await session.confirmArchiveProject(projectId: precheck.project.id)
                    }
                }
                Button(L("取消", "Cancel"), role: .cancel) { pendingArchive = nil }
            } message: { precheck in
                Text(ProjectArchivePrompt.message(for: precheck))
            }
        }
    }
}

/// iOS 新建项目 sheet
struct ProjectCreateSheet: View {
    let leadCandidates: [Bot]
    let defaultLeadId: String?
    let onSubmit: (String, String?, String?) async -> Project?
    let onCreated: (Project) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ProjectCreateForm(
                leadCandidates: leadCandidates,
                defaultLeadId: defaultLeadId,
                onSubmit: onSubmit,
                onCreated: onCreated,
                onCancel: onCancel
            )
            .navigationTitle(L("新建项目", "New Project"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("取消", "Cancel")) { onCancel() }
                        .tint(.primary)
                }
            }
        }
    }
}

/// iOS 已归档项目只读列表 sheet
struct ArchivedProjectsSheet: View {
    let entries: [ArchivedProjectEntry]
    let onSelect: (ArchivedProjectEntry) -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ArchivedProjectsView(entries: entries) { entry in
                onClose()
                onSelect(entry)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("完成", "Done")) { onClose() }
                        .tint(.primary)
                }
            }
        }
    }
}
