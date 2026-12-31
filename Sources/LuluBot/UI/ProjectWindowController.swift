import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目独立窗口外壳：两栏 `ChatSplitWindowController`（左纯色不透明项目会话列表 + 右聊天区），复用对话面板与自绘上下渐隐层
@MainActor
final class ProjectStandaloneWindowController: ChatSplitWindowController {
    private let projectWindowState: ProjectWindowState
    private let actions: ChatWindowActions
    private let conversationPane: ConversationPaneController
    private let detailContainer = NSViewController()
    private let emptyHost = NSHostingView(rootView: AnyView(EmptyView()))
    private let detailItem: NSSplitViewItem
    /// 当前右侧是否展示对话面板
    private var showsConversation = false
    /// 上一次已应用的详情状态（相同则跳过重复 apply）
    private var lastDetailState: DetailState?

    init(state: AppState, projectWindowState: ProjectWindowState, actions: ChatWindowActions) {
        self.projectWindowState = projectWindowState
        self.actions = actions
        let context = ChatWindowContext(state: state, mode: .standaloneProject(projectWindowState))
        conversationPane = ConversationPaneController(state: state, context: context, actions: actions)
        detailItem = NSSplitViewItem(viewController: detailContainer)
        super.init(state: state, context: context)
        detailContainer.view = NSView()
        emptyHost.sizingOptions = []
        emptyHost.safeAreaRegions = []
    }

    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        addOpaqueSidebarItem(rootView: ProjectWindowSidebar(state: state, projectWindowState: projectWindowState, actions: actions))

        detailContainer.addChild(conversationPane)
        detailContainer.view.pinFullSizeSubview(conversationPane.view)
        detailContainer.view.pinFullSizeSubview(emptyHost)
        // 不画系统标题栏分隔线
        detailItem.titlebarSeparatorStyle = .none
        addSplitViewItem(detailItem)

        installShortcutsHost()
        observeDetailState()
    }

    /// 观察当前选中会话与项目存在性，切换对话面板 / 空态
    private func observeDetailState() {
        let detail = withObservationTracking {
            DetailState(
                projectExists: context.connection?.session.mirror.project(id: projectWindowState.projectRef.projectId) != nil,
                hasTarget: context.target != nil,
                hasRef: projectWindowState.selectedConversationRef != nil
            )
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeDetailState() }
        }
        guard detail != lastDetailState else { return }
        lastDetailState = detail
        apply(detail)
    }

    private struct DetailState: Equatable {
        let projectExists: Bool
        let hasTarget: Bool
        let hasRef: Bool
    }

    private func apply(_ detail: DetailState) {
        let showConversation = detail.projectExists && detail.hasTarget && detail.hasRef
        if showConversation {
            if !showsConversation || conversationPane.view.isHidden {
                conversationPane.view.isHidden = false
                emptyHost.isHidden = true
                emptyHost.rootView = AnyView(EmptyView())
                showsConversation = true
            }
        } else {
            showsConversation = false
            conversationPane.view.isHidden = true
            emptyHost.isHidden = false
            let connection = context.connection
            let project = connection?.session.mirror.project(id: projectWindowState.projectRef.projectId)
            emptyHost.rootView = AnyView(
                ProjectWindowEmptyView(
                    project: project,
                    resolveMembers: { [weak self] in
                        guard let self else { return [] }
                        return self.context.connection?.session.mirror.members(of: self.projectWindowState.projectRef.projectId) ?? []
                    },
                    remoteFiles: connection?.session.remoteFiles
                ) { [weak self] bot in
                    guard let self, let connection = self.context.connection,
                          let project = connection.session.mirror.project(id: self.projectWindowState.projectRef.projectId) else { return }
                    self.state.startProjectDraft(
                        projectId: project.id,
                        botId: bot.id,
                        on: connection,
                        in: self.projectWindowState
                    )
                }
                .background {
                    DS.Surface.pageBackground.allowsHitTesting(false)
                }
                .environment(\.remoteFiles, context.remoteFiles)
            )
        }
    }
}
