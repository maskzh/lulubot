import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// iOS 新建项目 sheet（取消 / 创建按钮由共享表单提供）
struct ProjectCreateSheet: View {
    let session: EngineSession
    let onSubmit: (String, String?, String?, NewProjectLead?) async -> Bool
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
