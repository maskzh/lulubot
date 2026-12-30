import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目独立窗口左侧栏：不透明纯色底 + 红绿灯安全区 + 项目信息 + 平铺项目会话列表（无毛玻璃）
struct ProjectWindowSidebar: View {
    @Bindable var state: AppState
    let projectWindowState: ProjectWindowState

    @State private var isProjectInfoPresented = false
    @State private var newThreadMenuAnchor = NativeMenuAnchorBox()
    @State private var pendingRenameThread: BotThread?
    @State private var renameTitle = ""

    private var connection: MacConnection? {
        state.pool.connection(for: projectWindowState.projectRef.serverId)
    }

    var body: some View {
        let _ = state.clientPreferences.language
        let project = connection?.session.mirror.project(id: projectWindowState.projectRef.projectId)
        VStack(spacing: 0) {
            header(project: project, connection: connection)
            if let project, project.status != .active {
                ProjectReadOnlyNotice(project: project)
                    .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
                    .padding(.bottom, DS.Spacing.sm)
            }
            Rectangle()
                .fill(DS.Stroke.sidebarSeparator)
                .frame(height: DS.Stroke.thin)
            listContent(project: project, connection: connection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            DS.Surface.sidebarBackground
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .overlay(alignment: .trailing) {
            Rectangle()
                .fill(DS.Stroke.sidebarSeparator)
                .frame(width: DS.Stroke.thin)
                .allowsHitTesting(false)
        }
        .environment(\.remoteFiles, connection?.session.remoteFiles ?? state.fallbackRemoteFiles)
        .projectThreadRenameAlert(
            session: connection?.session,
            pendingThread: $pendingRenameThread,
            title: $renameTitle
        )
    }

    /// 顶部：红绿灯安全区 + 同行右侧新建会话按钮 + 项目信息行
    private func header(project: Project?, connection: MacConnection?) -> some View {
        VStack(spacing: DS.Spacing.md) {
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                if let project, project.status == .active, let connection {
                    Button {
                        presentNewThread(project: project, connection: connection)
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: DS.FontSize.lg, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: SidebarMetrics.createButtonSize, height: SidebarMetrics.createButtonSize)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .nativeMenuAnchor(newThreadMenuAnchor)
                    .accessibilityLabel(L("新建会话", "New Session"))
                    .help(L("新建会话", "New Session"))
                }
            }
            .frame(height: WindowLayout.controlHeight)
            .padding(.top, WindowLayout.edgeVerticalInset)
            // 顶行与主窗口顶部控件保持 12pt 外边距
            .padding(.horizontal, SidebarMetrics.horizontalPadding)
            if let project, let connection {
                projectInfoRow(project: project, connection: connection)
            }
        }
        .padding(.bottom, DS.Spacing.md)
    }

    /// 点右上角「+」：单成员直接开草稿，多成员在按钮下方弹出原生成员菜单
    private func presentNewThread(project: Project, connection: MacConnection) {
        let members = connection.session.mirror.members(of: project.id)
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            openDraft(botId: bot.id, on: connection)
            return
        }
        NativeMenuPresenter.present(
            ProjectNewThreadMenu.model(members: members, remoteFiles: connection.session.remoteFiles) { bot in
                openDraft(botId: bot.id, on: connection)
            },
            from: newThreadMenuAnchor,
            placement: .belowTrailing
        )
    }

    /// 为指定成员在项目独立窗口开启懒创建草稿会话
    private func openDraft(botId: String, on connection: MacConnection) {
        state.startProjectDraft(
            projectId: projectWindowState.projectRef.projectId,
            botId: botId,
            on: connection,
            in: projectWindowState
        )
    }

    /// 项目信息行：圆角方形图标 + 单行项目名，点击弹出项目信息 Sheet
    private func projectInfoRow(project: Project, connection: MacConnection) -> some View {
        let overview = connection.session.mirror.projectOverview(projectId: project.id)
        let shape = RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
        return Button {
            isProjectInfoPresented.toggle()
        } label: {
            HStack(spacing: DS.Spacing.md) {
                ProjectIcon(
                    name: project.name,
                    size: SidebarMetrics.projectTreeAvatarSize,
                    hasWaitingConfirmation: overview?.hasWaitingConfirmation ?? false
                )
                Text(project.name)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
            .padding(.vertical, DS.Spacing.sm)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .hoverSidebarRow(in: shape, isSelected: false)
        // 与下方列表共用 listHorizontalPadding，悬停底块上下等宽齐平
        .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
        .macSheet(isPresented: $isProjectInfoPresented, sizing: .form) { size in
            ProjectInfoSheet(
                session: connection.session,
                projectId: project.id,
                size: size,
                onClose: { isProjectInfoPresented = false },
                onOpenThread: { threadId in
                    state.selectProjectWindowThread(threadId, in: projectWindowState, on: connection)
                }
            )
        }
        .accessibilityLabel(project.name)
        .help(project.name)
    }

    /// 会话列表主体：平铺项目主页开放会话行，空项目 / 已删除项目给出占位提示
    @ViewBuilder
    private func listContent(project: Project?, connection: MacConnection?) -> some View {
        if let connection {
            let rows = project.map { connection.session.mirror.projectWindowRows(projectId: $0.id) } ?? []
            if rows.isEmpty {
                emptyHint(project: project)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    LazyVStack(spacing: SidebarMetrics.rowSpacing) {
                        ForEach(rows) { row in
                            ProjectWindowThreadRow(
                                row: row,
                                isSelected: projectWindowState.selectedThreadId == row.id,
                                isProjectActive: project?.status == .active,
                                onSelect: {
                                    state.selectProjectWindowThread(row.id, in: projectWindowState, on: connection)
                                },
                                onComplete: {
                                    Task { @MainActor in _ = await connection.session.closeThread(threadId: row.thread.id) }
                                },
                                menu: {
                                    ProjectThreadRowMenu.model(
                                        row: row,
                                        isProjectActive: project?.status == .active,
                                        connection: connection,
                                        state: state,
                                        onRename: { thread in
                                            renameTitle = thread.title
                                            pendingRenameThread = thread
                                        }
                                    )
                                }
                            )
                            .equatable()
                            .environment(\.remoteFiles, connection.session.remoteFiles)
                        }
                    }
                    .padding(.horizontal, SidebarMetrics.listHorizontalPadding)
                    .padding(.vertical, DS.Spacing.sm)
                }
                .scrollIndicators(.never)
                .scrollEdgeEffectStyle(.soft, for: .all)
            }
        } else {
            SidebarEmptyHint(
                symbol: "folder.badge.questionmark",
                title: L("项目已不存在", "Project Not Found"),
                message: L("该项目所在的服务器已移除", "The server for this project was removed")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    /// 项目为空 / 已归档 / 已删除时的侧栏占位提示
    private func emptyHint(project: Project?) -> some View {
        if let project {
            if project.status == .active {
                return SidebarEmptyHint(
                    symbol: "bubble.left.and.bubble.right",
                    title: L("还没有会话", "No Sessions Yet"),
                    message: L("点右上角 + 新建会话", "Click + at the top to start a new session")
                )
            }
            return SidebarEmptyHint(
                symbol: "bubble.left.and.bubble.right",
                title: L("暂无开放会话", "No Open Sessions"),
                message: L("已归档项目仅可查看历史会话", "Archived projects are read-only")
            )
        }
        return SidebarEmptyHint(
            symbol: "folder.badge.questionmark",
            title: L("项目已不存在", "Project Not Found"),
            message: L("该项目可能已被删除", "This project may have been deleted")
        )
    }
}

/// 项目侧栏会话行（项目独立窗口与主窗口侧栏项目会话树共用）：成员头像 + 状态点、会话标题、相对时间、实时动态 / 等你确认橙色突出、未读角标，悬停右侧显示飞书风「完成」钩号按钮
/// 主窗口侧栏项目树由表格统一提供右键菜单，传 nil 不挂载 `NativeContextMenuOverlay`；项目独立窗口传菜单闭包
struct ProjectWindowThreadRow: View, Equatable {
    let row: ProjectHomeRow
    let isSelected: Bool
    let isProjectActive: Bool
    let onSelect: @MainActor () -> Void
    /// 悬停右侧「完成」按钮回调（非活跃项目 / 默认会话 / 本地草稿 / 已关闭会话不展示）
    var onComplete: (@MainActor () -> Void)? = nil
    /// 右键菜单构建闭包（nil 表示由外层表格提供菜单或不需要菜单）
    var menu: (@MainActor () -> MenuModel)? = nil

    /// 行悬停态：控制右侧「完成」钩号与渐隐遮罩显隐
    @State private var isHovering = false

    /// 仅按展示数据比较，事件刷新时未变化的行跳过重建（闭包不参与比较）
    nonisolated static func == (lhs: ProjectWindowThreadRow, rhs: ProjectWindowThreadRow) -> Bool {
        lhs.row == rhs.row
            && lhs.isSelected == rhs.isSelected
            && lhs.isProjectActive == rhs.isProjectActive
    }

    /// 指定会话行是否支持快速完成（纯逻辑，供视图与单测共用）
    nonisolated static func supportsQuickComplete(row: ProjectHomeRow, isProjectActive: Bool) -> Bool {
        isProjectActive && !row.thread.isDefault && !row.thread.isDraft && !row.isClosed
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: SidebarMetrics.rowCornerRadius, style: .continuous)
    }

    private var showsCompleteAction: Bool {
        isHovering && onComplete != nil && Self.supportsQuickComplete(row: row, isProjectActive: isProjectActive)
    }

    var body: some View {
        Group {
            if let menu {
                rowInteractiveBody.nativeContextActions(menu)
            } else {
                rowInteractiveBody
            }
        }
        .help(row.previewText)
        .background(isSelected ? DS.Surface.sidebarSelectionFill : AnyShapeStyle(.clear), in: shape)
        .hoverSidebarRow(in: shape, isSelected: isSelected)
        .onHover { isHovering = $0 }
    }

    private var rowInteractiveBody: some View {
        Button(action: onSelect) {
            maskedRowContent
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            if showsCompleteAction, let onComplete {
                Button(action: onComplete) {
                    Image(systemName: "checkmark")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(
                            width: SidebarMetrics.completeActionButtonSize,
                            height: SidebarMetrics.completeActionButtonSize
                        )
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverIconButton()
                .padding(.trailing, SidebarMetrics.rowHorizontalPadding)
                .accessibilityLabel(L("完成", "Complete"))
                .help(L("完成", "Complete"))
            }
        }
        .animation(DS.Motion.hover, value: showsCompleteAction)
    }

    /// 悬停显示「完成」按钮时对右侧加透明渐隐遮罩，让时间与未读角标柔和淡出、不引发文字重排跳动
    @ViewBuilder
    private var maskedRowContent: some View {
        if showsCompleteAction {
            rowContent.mask {
                HStack(spacing: 0) {
                    Color.black
                    LinearGradient(
                        colors: [.black, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: SidebarMetrics.completeActionFadeWidth)
                    Color.clear
                        .frame(width: SidebarMetrics.completeActionReservedWidth)
                }
            }
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(alignment: .center, spacing: DS.Spacing.md) {
            avatar
            VStack(alignment: .leading, spacing: DS.Spacing.xxs) {
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    Text(row.thread.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: DS.Spacing.xxs)
                    Text(ChatTimeFormat.listStamp(row.lastActiveAt))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
                HStack(alignment: .center, spacing: DS.Spacing.xs) {
                    detailLine
                        .fixedPreviewLines(SidebarMetrics.projectTreePreviewLineLimit, font: .subheadline)
                    if row.unreadCount > 0 {
                        UnreadCountBadge(count: row.unreadCount)
                    }
                }
                // 单行预览低于未读角标高度时由本行补足，出现角标不引起行高跳动
                .frame(minHeight: DS.Control.unreadBadgeHeight)
            }
        }
        .padding(.horizontal, SidebarMetrics.rowHorizontalPadding)
        .padding(.vertical, SidebarMetrics.projectTreeRowVerticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(shape)
    }

    /// 副标题：跨 Bot 派单前缀次要色 + 实时动态正文（等你确认橙色突出、工作中主色、空闲次要色）
    private var detailLine: Text {
        let detail = Text(row.detailText).foregroundStyle(detailColor)
        guard let prefix = row.prefixText, !prefix.isEmpty else { return detail }
        return Text("\(prefix)\(L("：", ": "))").foregroundStyle(Color.secondary) + detail
    }

    private var detailColor: Color {
        switch row.statusLevel {
        case .waitingConfirmation: return .orange
        case .working: return .primary
        case .idle, .closed: return .secondary
        }
    }

    @ViewBuilder
    private var avatar: some View {
        if let bot = row.bot {
            BotAvatar(bot: bot, size: SidebarMetrics.projectTreeAvatarSize, status: avatarStatus)
        } else {
            Circle()
                .fill(DS.Surface.avatarNeutralFill)
                .frame(width: SidebarMetrics.projectTreeAvatarSize, height: SidebarMetrics.projectTreeAvatarSize)
        }
    }

    /// 头像状态圆点：等你确认 / 工作中对应运行时状态，空闲与已完成不显示
    private var avatarStatus: BotRuntimeState? {
        switch row.statusLevel {
        case .waitingConfirmation: return .blocked
        case .working: return .working
        case .idle, .closed: return nil
        }
    }
}

/// 项目独立窗口右侧空态（项目暂无会话 / 非活跃 / 已删除）
struct ProjectWindowEmptyView: View {
    let project: Project?
    /// 点击时实时读取项目最新成员（沿用项目成员既有排序，Lead 在首位），避免空态停留期间增删成员后拿到过期快照
    let resolveMembers: () -> [ProjectMember]
    /// 远程自定义头像渲染所用连接文件缓存
    let remoteFiles: RemoteFiles?
    let onNewDraft: (Bot) -> Void

    @State private var newThreadMenuAnchor = NativeMenuAnchorBox()

    var body: some View {
        Group {
            if let project {
                if project.status == .active {
                    ContentUnavailableView {
                        Label(L("还没有会话", "No Sessions Yet"), systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text(L("点右上角 + 或下方按钮新建会话", "Click + or the button below to start a new session"))
                    } actions: {
                        Button(L("新建会话", "New Session")) {
                            presentNewThread()
                        }
                        .buttonStyle(.bordered)
                        .nativeMenuAnchor(newThreadMenuAnchor)
                    }
                } else {
                    ContentUnavailableView(L("暂无开放会话", "No Open Sessions"), systemImage: "bubble.left.and.bubble.right")
                }
            } else {
                ContentUnavailableView(L("项目已不存在", "Project Not Found"), systemImage: "folder.badge.questionmark")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// 点新建会话按钮：单成员直接开草稿，多成员在按钮下方弹出原生成员菜单
    private func presentNewThread() {
        let members = resolveMembers()
        if let bot = ProjectNewThreadMenu.directBot(for: members) {
            onNewDraft(bot)
            return
        }
        NativeMenuPresenter.present(
            ProjectNewThreadMenu.model(members: members, remoteFiles: remoteFiles) { bot in
                onNewDraft(bot)
            },
            from: newThreadMenuAnchor,
            placement: .belowTrailing
        )
    }
}

/// 项目会话行原生右键菜单构建（项目独立窗口与主窗口侧栏项目会话树共用）：重命名 / 完成 / 在 Rex 或终端中打开会话
@MainActor
enum ProjectThreadRowMenu {
    static func model(
        row: ProjectHomeRow,
        isProjectActive: Bool,
        connection: MacConnection,
        state: AppState,
        onRename: @escaping (BotThread) -> Void
    ) -> MenuModel {
        var elements: [MenuElement] = []
        if isProjectActive {
            elements.append(.action(title: L("重命名", "Rename"), icon: .systemImage("pencil")) {
                onRename(row.thread)
            })
            if !row.thread.isDefault {
                elements.append(.action(title: L("完成", "Complete"), icon: .systemImage("checkmark.circle")) {
                    Task { @MainActor in _ = await connection.session.closeThread(threadId: row.thread.id) }
                })
            }
        }
        if let bot = row.bot {
            let entry = state.sessionTerminalEntry(for: connection)
            elements.append(.action(title: entry.openTitle, icon: .systemImage(SessionTerminalEntry.symbolName)) {
                state.sessionTerminalAction(for: row.thread, owner: bot, connection: connection).action()
            })
        }
        return MenuModel(elements: elements)
    }
}

/// 会话重命名对话框（项目独立窗口与主窗口侧栏项目会话树共用）
private struct ProjectThreadRenameAlertModifier: ViewModifier {
    let session: EngineSession?
    @Binding var pendingThread: BotThread?
    @Binding var title: String

    func body(content: Content) -> some View {
        content.alert(
            L("重命名会话", "Rename Session"),
            isPresented: Binding(
                get: { pendingThread != nil },
                set: { if !$0 { pendingThread = nil } }
            ),
            presenting: pendingThread
        ) { thread in
            TextField(L("会话名称", "Session Name"), text: $title)
            Button(L("取消", "Cancel"), role: .cancel) { pendingThread = nil }
            Button(L("确定", "OK")) {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    session?.perform(.renameThread(threadId: thread.id, title: trimmed))
                }
                pendingThread = nil
            }
        }
    }
}

extension View {
    /// 挂载会话重命名对话框
    func projectThreadRenameAlert(
        session: EngineSession?,
        pendingThread: Binding<BotThread?>,
        title: Binding<String>
    ) -> some View {
        modifier(ProjectThreadRenameAlertModifier(session: session, pendingThread: pendingThread, title: title))
    }
}
