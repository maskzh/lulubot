import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 顶栏项目标题胶囊：项目名 +「成员 · 话题」，短按打开项目信息页（push 到导航栈），长按弹出成员与话题
struct ProjectHeaderCapsuleView: View {
    let mirror: EngineMirror
    let project: Project
    let target: ChatTarget
    let onOpenInfo: () -> Void
    let onOpenMembers: () -> Void

    var body: some View {
        let liveProject = mirror.project(id: project.id) ?? project
        let liveTarget = mirror.target(for: target.thread.id) ?? target
        let topicItems = mirror.members(of: liveProject.id).flatMap(\.threads)
        ProjectHeaderCapsule(
            project: liveProject,
            bot: liveTarget.bot,
            thread: liveTarget.thread,
            showsMembersAffordance: false,
            openTopicCount: topicItems.count,
            hasOtherTopicActivity: topicItems.contains {
                $0.thread.id != liveTarget.thread.id && ($0.isBusy || $0.unreadCount > 0)
            }
        )
        .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
        .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
        .frame(height: DS.Control.capsuleHeight)
        .contentShape(.capsule)
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default) { onOpenInfo() }
        .accessibilityAction(named: Text(L("成员与话题", "Members & Topics"))) { onOpenMembers() }
    }
}

/// iOS 项目信息页（push 到导航栈，与 Bot 详情页对称）：共享 ProjectInfoView 自带归档预检与居中 alert 确认
struct ProjectInfoPage: View {
    let session: EngineSession
    let projectId: String

    var body: some View {
        ProjectInfoView(session: session, projectId: projectId)
            .navigationTitle(L("项目信息", "Project Info"))
            .navigationBarTitleDisplayMode(.inline)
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
        let members = mirror.members(of: projectId)
        let isActive = mirror.project(id: projectId)?.status == .active
        NavigationStack {
            ProjectMemberTopicsView(
                mirror: mirror,
                projectId: projectId,
                currentThreadId: currentThreadId,
                isReadOnly: !isActive,
                onSelectThread: onSelectThread,
                onNewTopic: onNewTopic,
                onRename: onRename,
                onClose: onClose
            )
            .navigationTitle(L("成员与话题", "Members & Topics"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if isActive, !members.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        if let member = members.first, members.count == 1 {
                            Button {
                                onNewTopic(member.bot)
                            } label: {
                                Image(systemName: "plus")
                            }
                            .accessibilityLabel(L("新话题", "New Topic"))
                        } else {
                            NativeMenuButton(
                                icon: .systemImage("plus"),
                                iconSize: DS.FontSize.lg,
                                accessibilityLabel: L("新话题", "New Topic"),
                                menu: { newTopicMenu(members: members) }
                            )
                            .tint(.primary)
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
    }

    /// 多成员时按成员列出新话题入口
    private func newTopicMenu(members: [ProjectMember]) -> MenuModel {
        MenuModel(title: L("开启新话题", "New Topic"), elements: members.map { member in
            .action(
                title: member.bot.name,
                subtitle: ProjectRoleBadge.title(for: member.role)
            ) {
                onNewTopic(member.bot)
            }
        })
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
                        Button(role: .close) { dismiss() }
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
                .environment(\.remoteFiles, session.remoteFiles)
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ArchivedProjectsView(items: items, serverName: serverName) { item in
                onSelect(item)
            }
            .navigationTitle(L("已归档项目", "Archived Projects"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
    }
}
