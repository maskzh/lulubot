import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// Mac 项目信息 Sheet：统一顶部 SheetHeader + 共享表单内容，尺寸按父窗口封顶
struct ProjectInfoSheet: View {
    let session: EngineSession
    let projectId: String
    /// 父窗口封顶后的 Sheet 内容尺寸
    let size: CGSize
    let onClose: () -> Void
    let onOpenThread: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            SheetHeader(title: L("项目信息", "Project Info"), onClose: onClose)
            ProjectInfoView(
                session: session,
                projectId: projectId,
                onOpenThread: { threadId in
                    onClose()
                    onOpenThread(threadId)
                },
                onDeleted: onClose
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: size.width, height: size.height)
        .background(DS.Surface.pageBackground)
        .environment(\.remoteFiles, session.remoteFiles)
    }
}
