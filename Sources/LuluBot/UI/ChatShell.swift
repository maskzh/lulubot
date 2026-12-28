import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 聊天窗口外壳（主窗口与 Bot 独立窗口共用）：
/// - 主窗口是 `NSSplitViewController`：普通不透明侧栏项承载三支柱侧栏，右侧主内容区由 `MainContentController` 在对话 / 项目主页 / 制品页之间切换。
/// - 窗口内容是 `NSSplitViewController`（滚动边缘虚化只在这种结构下生效）：承载对话面板的分栏项上下各挂一个 1pt 高的占位附属视图，
///   系统据此生成滚动边缘虚化；虚化范围跟随内容内边距（顶栏、输入框高度）；
///   嵌在 SwiftUI 里的滚动视图拿不到这个效果，所以外壳必须是 AppKit。
/// - 主窗口切到项目主页 / 制品页时移除占位附属视图，避免系统把虚化叠加到这些页面的 SwiftUI 滚动视图上。
enum ChatShell {
    /// 主窗口：侧栏 + 当前选中的会话 / 项目主页 / 制品页
    @MainActor
    static func mainController(state: AppState, actions: ChatWindowActions) -> NSViewController {
        MainWindowController(state: state, actions: actions)
    }

    /// Bot 独立窗口：固定一个跨服会话，无侧栏
    @MainActor
    static func standaloneController(state: AppState, conversationRef: ConversationRef, actions: ChatWindowActions) -> NSViewController {
        let context = ChatWindowContext(state: state, mode: .standaloneBot(conversationRef))
        let pane = ConversationPaneController(state: state, context: context, actions: actions)
        return StandaloneWindowController(state: state, context: context, pane: pane)
    }

    /// 项目独立窗口：左侧项目会话列表 + 右侧聊天区（两栏）
    @MainActor
    static func standaloneProjectController(
        state: AppState,
        projectWindowState: ProjectWindowState,
        actions: ChatWindowActions
    ) -> NSViewController {
        ProjectStandaloneWindowController(state: state, projectWindowState: projectWindowState, actions: actions)
    }
}

/// 主窗口：侧栏项（三支柱不透明侧栏）+ 右侧主内容区 + 引导页覆盖层
@MainActor
final class MainWindowController: NSSplitViewController {
    private let state: AppState
    private let context: ChatWindowContext
    private let actions: ChatWindowActions
    private let content: MainContentController
    private let detailItem: NSSplitViewItem
    private var topAccessory: NSSplitViewItemAccessoryViewController?
    private var bottomAccessory: NSSplitViewItemAccessoryViewController?
    private var onboarding: NSHostingView<AnyView>?
    /// 进入窗口时是否已请求刷新 Bot 状态（每个窗口只刷新一次）
    private var didRefreshBotStates = false
    /// 是否已把侧栏初始宽度调整为默认值
    private var didSetInitialSidebarWidth = false

    init(state: AppState, actions: ChatWindowActions) {
        let context = ChatWindowContext(state: state, mode: .main)
        self.state = state
        self.context = context
        self.actions = actions
        content = MainContentController(state: state, context: context, actions: actions)
        detailItem = NSSplitViewItem(viewController: content)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        // 不画分栏分隔线：侧栏靠底色与内容区区分（必须在加载视图前替换）
        splitView = BorderlessSplitView()
        splitView.isVertical = true
        super.loadView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let sidebarHost = NSHostingView(rootView: MacSidebarPane(state: state, actions: actions))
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
        // 保持侧栏宽度稳定，窗口缩放时优先调整右侧主区
        rail.holdingPriority = .init(rawValue: 260)
        addSplitViewItem(rail)

        // 附属视图上下不画系统分隔线，只保留滚动边缘虚化
        detailItem.titlebarSeparatorStyle = .none
        // 初始目的地为对话：上下各挂 1pt 占位附属视图（只占位，放真实内容会让系统虚化变成硬边）
        let top = ConversationPaneController.makeScrollAccessory()
        let bottom = ConversationPaneController.makeScrollAccessory()
        detailItem.addTopAlignedAccessoryViewController(top)
        detailItem.addBottomAlignedAccessoryViewController(bottom)
        topAccessory = top
        bottomAccessory = bottom
        content.onConversationActiveChange = { [weak self] active in
            self?.syncConversationAccessories(active: active)
        }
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
        observeOnboarding()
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
        onboarding?.frame = view.bounds
        // 首次布局把侧栏设为默认宽度，之后允许用户在最小 / 最大宽度间拖拽
        if !didSetInitialSidebarWidth, splitView.subviews.count >= 2, splitView.bounds.width > WindowLayout.sidebarWidth {
            didSetInitialSidebarWidth = true
            splitView.setPosition(WindowLayout.sidebarWidth, ofDividerAt: 0)
        }
    }

    /// 按主区目的地挂载 / 移除对话区的滚动虚化占位附属视图
    private func syncConversationAccessories(active: Bool) {
        if active {
            guard topAccessory == nil, bottomAccessory == nil else { return }
            let top = ConversationPaneController.makeScrollAccessory()
            let bottom = ConversationPaneController.makeScrollAccessory()
            detailItem.addTopAlignedAccessoryViewController(top)
            detailItem.addBottomAlignedAccessoryViewController(bottom)
            topAccessory = top
            bottomAccessory = bottom
            content.conversation.refreshSoftPockets()
        } else {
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

    /// 首次启动引导页盖在整个窗口上（完成引导后移除）
    private func observeOnboarding() {
        let needsOnboarding = withObservationTracking {
            state.needsOnboarding
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeOnboarding() }
        }
        if needsOnboarding, onboarding == nil {
            let host = NSHostingView(rootView: AnyView(OnboardingView(state: state).background(DS.Surface.pageBackground)))
            host.sizingOptions = []
            host.frame = view.bounds
            host.autoresizingMask = [.width, .height]
            view.addSubview(host)
            onboarding = host
        } else if !needsOnboarding {
            onboarding?.removeFromSuperview()
            onboarding = nil
        }
    }
}

/// 独立窗口外壳：单栏 `NSSplitViewController` 承载对话面板，保留滚动边缘虚化
@MainActor
final class StandaloneWindowController: NSSplitViewController {
    private let state: AppState
    private let context: ChatWindowContext
    private let pane: ConversationPaneController
    /// 进入窗口时是否已请求刷新 Bot 状态（每个窗口只刷新一次）
    private var didRefreshBotStates = false

    init(state: AppState, context: ChatWindowContext, pane: ConversationPaneController) {
        self.state = state
        self.context = context
        self.pane = pane
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        splitView = BorderlessSplitView()
        splitView.isVertical = true
        super.loadView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        let detail = NSSplitViewItem(viewController: pane)
        detail.addTopAlignedAccessoryViewController(ConversationPaneController.makeScrollAccessory())
        detail.addBottomAlignedAccessoryViewController(ConversationPaneController.makeScrollAccessory())
        // 附属视图上下不画系统分隔线，只保留滚动边缘虚化
        detail.titlebarSeparatorStyle = .none
        addSplitViewItem(detail)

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
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !didRefreshBotStates else { return }
        didRefreshBotStates = true
        let connection = context.connection
        Task { await state.refreshBotStates(on: connection) }
    }
}

/// 不画分隔线与拖拽圆点的分栏视图
final class BorderlessSplitView: NSSplitView {
    // 常量不需要主线程隔离：AppKit 在标题栏布局里调用它时，隔离检查会在运行时崩溃
    nonisolated override var dividerThickness: CGFloat { 0 }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        dividerStyle = .thin
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        dividerStyle = .thin
    }

    /// 禁止系统绘制分隔线，`.thick` 样式下 AppKit 会在分隔线正中额外画灰色拖拽圆点
    override func drawDivider(in _: NSRect) {}
}
