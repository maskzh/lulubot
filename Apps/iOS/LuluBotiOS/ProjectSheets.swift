import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 顶栏项目标题胶囊：项目名 +「成员 · 话题」，点击拉起成员与话题底部 sheet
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

/// iOS 项目成员与话题底部 sheet（复用 ThreadSwitcherList，自带切换、新建、重命名与关闭）
struct ProjectMemberTopicsSheet: View {
    let mirror: EngineMirror
    let projectId: String
    let currentThreadId: String?
    let onSelectThread: (String) -> Void
    let onNewTopic: (Bot) -> Void
    let onRename: (BotThread, String) -> Void
    let onClose: (BotThread) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ProjectMemberTopicsView(
                mirror: mirror,
                projectId: projectId,
                currentThreadId: currentThreadId,
                isReadOnly: mirror.project(id: projectId)?.status != .active,
                onSelectThread: onSelectThread,
                onNewTopic: onNewTopic,
                onRename: onRename,
                onClose: onClose
            )
            .navigationTitle(L("成员与话题", "Members & Topics"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("完成", "Done")) { dismiss() }
                        .tint(.primary)
                }
            }
        }
    }
}

/// iOS 项目进展清单底部 sheet（紧凑单行清单）
struct ProjectProgressSheet: View {
    let mirror: EngineMirror
    let projectId: String
    let onSelectThread: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ProjectProgressListView(mirror: mirror, projectId: projectId, onSelectThread: onSelectThread)
                .navigationTitle(L("进展", "Progress"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(L("完成", "Done")) { dismiss() }
                            .tint(.primary)
                    }
                }
        }
    }
}

/// iOS 项目信息 sheet：共享 ProjectInfoView 自带归档预检、居中原生 alert 确认并绑定原 EngineSession
struct ProjectInfoSheet: View {
    let session: EngineSession
    let projectId: String
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ProjectInfoView(session: session, projectId: projectId)
                .navigationTitle(L("项目信息", "Project Info"))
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

/// iOS 新建项目 sheet（取消 / 创建按钮由共享表单提供）
struct ProjectCreateSheet: View {
    let session: EngineSession
    let onSubmit: (String, String?, String?) async -> Bool
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            ProjectCreateForm(session: session, onSubmit: onSubmit, onCancel: onCancel)
                .navigationTitle(L("新建项目", "New Project"))
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// iOS 已归档项目只读列表 sheet
struct ArchivedProjectsSheet: View {
    let items: [ServerProjectItem<ConversationModels>]
    let serverName: (ServerProjectItem<ConversationModels>) -> String?
    let onSelect: (ServerProjectItem<ConversationModels>) -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            ArchivedProjectsView(items: items, serverName: serverName) { item in
                onClose()
                onSelect(item)
            }
            .navigationTitle(L("已归档项目", "Archived Projects"))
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
