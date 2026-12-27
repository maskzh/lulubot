import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 项目主页：共享 ProjectHomeView 承载话题列表，顶栏右侧为新建话题与项目信息（归档项目只留项目信息）
struct ProjectHomePage: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (BotThread) -> Void
    let onNewTopic: (Bot) -> Void

    @State private var isInfoPresented = false
    /// 项目信息 sheet 里点成员「新话题」后暂存，等 sheet 收起再进入懒创建草稿页
    @State private var pendingNewTopicBot: Bot?

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        let project = mirror.project(id: projectId)
        ProjectHomeView(session: session, projectId: projectId, onOpenThread: onOpenThread)
            .navigationTitle(project?.name ?? L("项目", "Project"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let project {
                    if project.status == .active {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            Button {
                                openDraft()
                            } label: {
                                Image(systemName: "plus")
                            }
                            .tint(.primary)
                            .accessibilityLabel(L("新建话题", "New Topic"))
                            Button {
                                isInfoPresented = true
                            } label: {
                                Image(systemName: "info.circle")
                            }
                            .tint(.primary)
                            .accessibilityLabel(L("项目信息", "Project Info"))
                        }
                    } else {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                isInfoPresented = true
                            } label: {
                                Image(systemName: "info.circle")
                            }
                            .tint(.primary)
                            .accessibilityLabel(L("项目信息", "Project Info"))
                        }
                    }
                }
            }
            .sheet(isPresented: $isInfoPresented, onDismiss: {
                guard let bot = pendingNewTopicBot else { return }
                pendingNewTopicBot = nil
                onNewTopic(bot)
            }) {
                NavigationStack {
                    ProjectInfoView(session: session, projectId: projectId) { bot in
                        pendingNewTopicBot = bot
                        isInfoPresented = false
                    }
                    .navigationTitle(L("项目信息", "Project Info"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(role: .close) { isInfoPresented = false }
                        }
                    }
                }
                .environment(\.remoteFiles, session.remoteFiles)
            }
    }

    /// 点右上角「+」：默认交给项目负责人，进入懒创建草稿页，发出首条消息才真正建话题
    private func openDraft() {
        guard let project = mirror.project(id: projectId) else { return }
        let lead = mirror.bots.first { $0.id == project.leadBotId } ?? mirror.bots.first
        guard let bot = lead else { return }
        onNewTopic(bot)
    }
}

/// 项目主页宿主控制器：携带所属服务器与项目，供导航宿主识别并避免重复压栈
@MainActor
final class ProjectHomeHostingController: UIHostingController<AnyView> {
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
