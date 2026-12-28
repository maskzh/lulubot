import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目顶栏：项目名胶囊、返回项目主页、权限提示与新建会话 / 项目信息（项目主页与项目上下文会话共用）
struct ProjectTopBar: View {
    @Bindable var state: AppState
    let context: ChatWindowContext
    let actions: ChatWindowActions

    /// 项目信息浮层（项目名胶囊与 info 按钮共用）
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
                    if context.showsBackToProjectHome {
                        TopBarBackToProjectButton { state.backToProjectHome() }
                    }
                    Spacer(minLength: 0)
                    if !state.missingPermissions.isEmpty {
                        TopBarPermissionButton(action: actions.onShowPermissions)
                    }
                    trailingControls(project: project, connection: connection)
                }
            }
        }
    }

    /// 项目主页顶栏中部：项目名胶囊，点击弹出项目信息 popover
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
            projectInfoPopover(project: project, connection: connection)
        }
        .accessibilityLabel(project.name)
        .help(project.name)
    }

    /// 项目信息浮层
    private func projectInfoPopover(project: Project, connection: MacConnection) -> some View {
        ProjectInfoView(session: connection.session, projectId: project.id)
            .frame(width: DS.Layout.popoverWidth)
            .frame(maxHeight: DS.Layout.popoverMaxHeight)
    }

    /// 项目主页顶栏右侧：新建会话（仅活跃项目）与项目信息
    private func trailingControls(project: Project, connection: MacConnection) -> some View {
        HStack(spacing: DS.Spacing.xxs) {
            if project.status == .active {
                Button {
                    state.startProjectDraft(projectId: project.id, botId: project.leadBotId, on: connection)
                } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(width: ChatTopBarMetrics.pillButtonWidth, height: WindowLayout.controlHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("新建会话", "New Session"))
                .help(L("新建会话", "New Session"))
            }
            Button {
                isProjectInfoPresented.toggle()
            } label: {
                Image(systemName: "info.circle")
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                    .frame(width: ChatTopBarMetrics.pillButtonWidth, height: WindowLayout.controlHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("项目信息", "Project Info"))
            .help(L("项目信息", "Project Info"))
        }
        .padding(.horizontal, DS.Spacing.xs)
        .frame(height: WindowLayout.controlHeight)
        .glassEffect(.regular.interactive(), in: .capsule)
    }
}
