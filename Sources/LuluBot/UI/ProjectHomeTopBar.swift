import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目主页顶栏：居中的项目名胶囊（点击打开项目信息 popover）+ 权限提示 + 活跃项目单个圆形玻璃新建会话按钮
struct ProjectHomeTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    /// 项目信息浮层（项目名胶囊点击打开）
    @State private var isProjectInfoPresented = false

    var body: some View {
        let _ = state.clientPreferences.language
        if let home = context.projectHomeRef,
           let connection = context.projectHomeConnection,
           let project = connection.session.mirror.project(id: home.projectId) {
            bar(project: project, connection: connection)
                .modifier(ChatTopBarChrome(context: context))
        }
    }

    private func bar(project: Project, connection: MacConnection) -> some View {
        GlassEffectContainer(spacing: DS.Spacing.md) {
            ZStack {
                projectHomeCenter(project: project, connection: connection)
                HStack(spacing: DS.Spacing.md) {
                    Spacer(minLength: 0)
                    if !state.missingPermissions.isEmpty {
                        TopBarPermissionButton(action: actions.onShowPermissions)
                    }
                    if project.status == .active {
                        newSessionButton(project: project, connection: connection)
                    }
                }
            }
        }
    }

    /// 顶栏中部：项目名胶囊，点击弹出项目信息 popover
    private func projectHomeCenter(project: Project, connection: MacConnection) -> some View {
        Button {
            isProjectInfoPresented.toggle()
        } label: {
            HStack(spacing: DS.Spacing.sm) {
                ProjectIcon(size: DS.Avatar.md)
                Text(project.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: DS.Control.sessionHeaderTitleMaxWidth, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.leading, DS.Control.sessionHeaderLeadingPadding)
            .padding(.trailing, DS.Control.sessionHeaderTrailingPadding)
            .frame(height: WindowLayout.controlHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .popover(isPresented: $isProjectInfoPresented, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            ProjectInfoView(session: connection.session, projectId: project.id)
                .frame(width: DS.Layout.popoverWidth)
                .frame(maxHeight: DS.Layout.popoverMaxHeight)
        }
        .nativeContextActions {
            MenuModel(elements: [
                .action(title: L("在新窗口中打开", "Open in New Window"), icon: .systemImage("macwindow.badge.plus")) {
                    actions.onOpenProjectWindow?(ProjectHomeRef(serverId: connection.id, projectId: project.id), nil)
                },
            ])
        }
        .accessibilityLabel(project.name)
        .help(project.name)
    }

    /// 活跃项目右侧单个圆形玻璃「新建会话」按钮
    private func newSessionButton(project: Project, connection: MacConnection) -> some View {
        Button {
            state.startProjectDraft(projectId: project.id, botId: project.leadBotId, on: connection)
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
                .frame(width: WindowLayout.controlHeight, height: WindowLayout.controlHeight)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(L("新建会话", "New Session"))
        .help(L("新建会话", "New Session"))
    }
}
