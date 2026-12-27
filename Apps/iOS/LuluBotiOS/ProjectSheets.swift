import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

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
