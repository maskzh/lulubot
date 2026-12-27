import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 项目进展独立页：原生分组列表 + 底部悬浮 Liquid Glass 主按钮（继续对话 / 查看对话）
struct ProjectProgressPage: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (String) -> Void
    let onOpenInfo: () -> Void
    @State private var isOpeningThread = false

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        Group {
            if let project = mirror.project(id: projectId) {
                VStack(spacing: 0) {
                    ProjectProgressListView(mirror: mirror, projectId: projectId, onSelectThread: onOpenThread)
                    bottomAction(project)
                }
                .background(Color(.systemGroupedBackground))
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { onOpenInfo() } label: {
                            Image(systemName: "info.circle")
                        }
                        .tint(.primary)
                        .accessibilityLabel(L("项目信息", "Project Info"))
                    }
                }
            } else {
                ContentUnavailableView(L("项目已不存在", "Project Not Found"), systemImage: "folder.badge.questionmark")
                    .navigationTitle(L("项目进展", "Project Progress"))
                    .navigationBarTitleDisplayMode(.inline)
            }
        }
    }

    /// 底部主按钮：活跃项目显示续聊目标与未读角标，只读项目仅提供查看对话
    @ViewBuilder
    private func bottomAction(_ project: Project) -> some View {
        let isActive = project.status == .active
        let resumeThread = mirror.projectResumeThread(
            for: projectId,
            lastVisitedThreadId: mirror.lastVisitedThreadByProject[projectId]
        )
        let unreadCount = isActive ? mirror.projectUnreadCount(projectId: projectId) : 0
        let title: String = {
            if !isActive { return L("查看对话", "View Conversation") }
            if let resumeThread { return L("继续对话 · \(resumeThread.title)", "Continue · \(resumeThread.title)") }
            return L("开始对话", "Start Conversation")
        }()
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            Button { openResumeThread() } label: {
                HStack(spacing: DS.Spacing.sm) {
                    Image(systemName: isActive ? "bubble.left.and.bubble.right" : "eye")
                    Text(title)
                        .lineLimit(1)
                    if unreadCount > 0 {
                        UnreadCountBadge(count: unreadCount)
                    }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(isActive ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(Color.primary))
                .padding(.horizontal, DS.Spacing.xl)
                .frame(minHeight: DS.Control.capsuleHeight)
                .contentShape(.capsule)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .disabled(isOpeningThread)
            .accessibilityLabel(title)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.vertical, DS.Spacing.md)
    }

    private func openResumeThread() {
        guard !isOpeningThread else { return }
        isOpeningThread = true
        Task { @MainActor in
            defer { isOpeningThread = false }
            guard let threadId = await session.resumeProjectThread(for: projectId) else { return }
            onOpenThread(threadId)
        }
    }
}

/// 项目进展页宿主控制器：携带所属服务器与项目，供导航宿主识别栈结构与预热排序
@MainActor
final class ProjectProgressHostingController: UIHostingController<AnyView> {
    let serverId: String
    let projectId: String

    init(serverId: String, projectId: String, rootView: AnyView) {
        self.serverId = serverId
        self.projectId = projectId
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}
