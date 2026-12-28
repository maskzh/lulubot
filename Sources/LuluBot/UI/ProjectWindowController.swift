import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 项目独立窗口外壳：两栏 `NSSplitViewController`（左纯色不透明项目会话列表 + 右聊天区），复用对话面板与上下软虚化
@MainActor
final class ProjectStandaloneWindowController: NSSplitViewController {
    private let state: AppState
    private let projectWindowState: ProjectWindowState
    private let context: ChatWindowContext
    private let actions: ChatWindowActions
    private let conversationPane: ConversationPaneController
    private let detailContainer = NSViewController()
    private let emptyHost = NSHostingView(rootView: AnyView(EmptyView()))
    private let detailItem: NSSplitViewItem
    private var topAccessory: NSSplitViewItemAccessoryViewController?
    private var bottomAccessory: NSSplitViewItemAccessoryViewController?
    /// 进入窗口时是否已请求刷新 Bot 状态（每个窗口只刷新一次）
    private var didRefreshBotStates = false
    /// 是否已把侧栏初始宽度调整为默认值
    private var didSetInitialSidebarWidth = false
    /// 当前右侧是否展示对话面板
    private var showsConversation = false
    /// 上一次已应用的详情状态（相同则跳过重复 apply 与虚化刷新）
    private var lastDetailState: DetailState?

    init(state: AppState, projectWindowState: ProjectWindowState, actions: ChatWindowActions) {
        self.state = state
        self.projectWindowState = projectWindowState
        self.actions = actions
        let context = ChatWindowContext(state: state, mode: .standaloneProject(projectWindowState))
        self.context = context
        conversationPane = ConversationPaneController(state: state, context: context, actions: actions)
        detailItem = NSSplitViewItem(viewController: detailContainer)
        super.init(nibName: nil, bundle: nil)
        detailContainer.view = NSView()
        emptyHost.sizingOptions = []
        emptyHost.safeAreaRegions = []
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        // 不画分栏分隔线：左侧栏靠底色与右缘细线区分
        splitView = BorderlessSplitView()
        splitView.isVertical = true
        super.loadView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let sidebarHost = NSHostingView(
            rootView: ProjectWindowSidebar(state: state, projectWindowState: projectWindowState)
        )
        sidebarHost.sizingOptions = []
        // 侧栏顶部自行按红绿灯安全区摆放，不再叠加标题栏安全区
        sidebarHost.safeAreaRegions = []
        sidebarHost.translatesAutoresizingMaskIntoConstraints = false
        // 普通不透明分栏项：避免系统对 .sidebar 强制套用浮动毛玻璃透底，纯色侧栏铺满整高
        let railController = NSViewController()
        railController.view = NSView()
        railController.view.addSubview(sidebarHost)
        NSLayoutConstraint.activate([
            sidebarHost.leadingAnchor.constraint(equalTo: railController.view.leadingAnchor),
            sidebarHost.trailingAnchor.constraint(equalTo: railController.view.trailingAnchor),
            sidebarHost.topAnchor.constraint(equalTo: railController.view.topAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: railController.view.bottomAnchor),
        ])
        let rail = NSSplitViewItem(viewController: railController)
        rail.minimumThickness = WindowLayout.sidebarMinWidth
        rail.maximumThickness = WindowLayout.sidebarMaxWidth
        rail.canCollapse = false
        rail.titlebarSeparatorStyle = .none
        // 保持侧栏宽度稳定，窗口缩放时优先调整右侧聊天区
        rail.holdingPriority = .init(rawValue: 260)
        addSplitViewItem(rail)

        detailContainer.addChild(conversationPane)
        conversationPane.view.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.view.addSubview(conversationPane.view)
        emptyHost.translatesAutoresizingMaskIntoConstraints = false
        detailContainer.view.addSubview(emptyHost)
        NSLayoutConstraint.activate([
            conversationPane.view.leadingAnchor.constraint(equalTo: detailContainer.view.leadingAnchor),
            conversationPane.view.trailingAnchor.constraint(equalTo: detailContainer.view.trailingAnchor),
            conversationPane.view.topAnchor.constraint(equalTo: detailContainer.view.topAnchor),
            conversationPane.view.bottomAnchor.constraint(equalTo: detailContainer.view.bottomAnchor),
            emptyHost.leadingAnchor.constraint(equalTo: detailContainer.view.leadingAnchor),
            emptyHost.trailingAnchor.constraint(equalTo: detailContainer.view.trailingAnchor),
            emptyHost.topAnchor.constraint(equalTo: detailContainer.view.topAnchor),
            emptyHost.bottomAnchor.constraint(equalTo: detailContainer.view.bottomAnchor),
        ])
        // 附属视图上下不画系统分隔线，只保留滚动边缘虚化
        detailItem.titlebarSeparatorStyle = .none
        addSplitViewItem(detailItem)

        let shortcuts = PassthroughHostingView(rootView: ShellShortcutsHost(state: state, context: context))
        shortcuts.sizingOptions = []
        shortcuts.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(shortcuts)
        NSLayoutConstraint.activate([
            shortcuts.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            shortcuts.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            shortcuts.topAnchor.constraint(equalTo: view.topAnchor),
            shortcuts.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        observeDetailState()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !didRefreshBotStates else { return }
        didRefreshBotStates = true
        let connection = context.connection
        Task { await state.refreshBotStates(on: connection) }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // 首次布局把侧栏设为默认宽度，之后允许用户在最小 / 最大宽度间拖拽
        if !didSetInitialSidebarWidth, splitView.subviews.count >= 2, splitView.bounds.width > WindowLayout.sidebarWidth {
            didSetInitialSidebarWidth = true
            splitView.setPosition(WindowLayout.sidebarWidth, ofDividerAt: 0)
        }
    }

    /// 观察当前选中会话与项目存在性，切换对话面板 / 空态并挂载或卸载上下虚化占位附属视图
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
            mountAccessoriesIfNeeded()
            conversationPane.refreshSoftPockets()
        } else {
            showsConversation = false
            conversationPane.view.isHidden = true
            unmountAccessories()
            emptyHost.isHidden = false
            let connection = context.connection
            let project = connection?.session.mirror.project(id: projectWindowState.projectRef.projectId)
            emptyHost.rootView = AnyView(
                ProjectWindowEmptyView(project: project) { [weak self] in
                    guard let self, let connection = self.context.connection,
                          let project = connection.session.mirror.project(id: self.projectWindowState.projectRef.projectId) else { return }
                    self.state.startProjectDraft(
                        projectId: project.id,
                        botId: project.leadBotId,
                        on: connection,
                        in: self.projectWindowState
                    )
                }
                .background(DS.Surface.pageBackground)
                .environment(\.remoteFiles, context.remoteFiles)
            )
        }
    }

    private func mountAccessoriesIfNeeded() {
        guard topAccessory == nil, bottomAccessory == nil else { return }
        let top = ConversationPaneController.makeScrollAccessory()
        let bottom = ConversationPaneController.makeScrollAccessory()
        detailItem.addTopAlignedAccessoryViewController(top)
        detailItem.addBottomAlignedAccessoryViewController(bottom)
        topAccessory = top
        bottomAccessory = bottom
    }

    private func unmountAccessories() {
        if let top = topAccessory,
           let index = detailItem.topAlignedAccessoryViewControllers.firstIndex(of: top) {
            detailItem.removeTopAlignedAccessoryViewController(at: index)
        }
        topAccessory = nil
        if let bottom = bottomAccessory,
           let index = detailItem.bottomAlignedAccessoryViewControllers.firstIndex(of: bottom) {
            detailItem.removeBottomAlignedAccessoryViewController(at: index)
        }
        bottomAccessory = nil
    }
}
