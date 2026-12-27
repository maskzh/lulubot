import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 项目进展独立页：纯看板，按状态分组展示项目进展卡片
struct ProjectProgressPage: View {
    let session: EngineSession
    let projectId: String
    let onOpenThread: (String) -> Void

    private var mirror: EngineMirror { session.mirror }

    var body: some View {
        Group {
            if mirror.project(id: projectId) != nil {
                ProjectProgressListView(mirror: mirror, projectId: projectId, onSelectThread: onOpenThread)
                    .background(Color(.systemGroupedBackground))
            } else {
                ContentUnavailableView(L("项目已不存在", "Project Not Found"), systemImage: "folder.badge.questionmark")
            }
        }
        .navigationTitle(L("项目进展", "Project Progress"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 项目进展页宿主控制器：携带所属服务器与项目，供导航宿主识别跳转来源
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
