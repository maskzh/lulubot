import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 聊天窗口外壳（主窗口与 Bot 独立窗口共用）：
/// - 主窗口是 `NSSplitViewController`：普通不透明侧栏项承载三支柱侧栏，右侧主内容区由 `MainContentController` 在对话 / 项目主页 / 制品页之间切换。
/// - 窗口内容是 `NSSplitViewController`：承载对话面板的分栏项不再挂载系统滚动边缘虚化的占位附属视图，
///   上下柔化由对话面板自绘的 `EdgeFadeView` 渐隐层负责，切到其他页面时随对话面板一起隐藏。
/// - 主窗口切到项目主页 / 制品页时不会把虚化叠加到这些页面的滚动视图上。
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

/// 三个窗口分栏外壳（主窗口 / 独立聊天窗 / 独立项目窗）的公共基类：
/// 统一托管无分隔线分栏、不透明侧栏项、首次默认侧栏宽度、快捷键宿主与首次进入刷新 Bot 状态。
@MainActor
class ChatSplitWindowController: NSSplitViewController {
    let state: AppState
    let context: ChatWindowContext
    /// 进入窗口时是否已请求刷新 Bot 状态（每个窗口只刷新一次）
    private var didRefreshBotStates = false
    /// 是否已把侧栏初始宽度调整为记录值 / 默认值
    private var didSetInitialSidebarWidth = false
    /// 侧栏宽度持久化键（三种分栏窗口共用，重装 / 重启后保持用户拖拽的宽度）
    private static let sidebarWidthDefaultsKey = "LuluBotSidebarWidth"

    /// 恢复侧栏宽度：无记录用默认宽度，有记录夹在可拖拽范围内
    static func restoredSidebarWidth(defaults: UserDefaults = .standard) -> CGFloat {
        let saved = defaults.double(forKey: sidebarWidthDefaultsKey)
        guard saved > 0 else { return WindowLayout.sidebarWidth }
        return min(max(saved, WindowLayout.sidebarMinWidth), WindowLayout.sidebarMaxWidth)
    }

    /// 记录用户拖拽后的侧栏宽度
    static func saveSidebarWidth(_ width: CGFloat, defaults: UserDefaults = .standard) {
        defaults.set(Double(width), forKey: sidebarWidthDefaultsKey)
    }

    init(state: AppState, context: ChatWindowContext) {
        self.state = state
        self.context = context
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        // 不画分栏分隔线：侧栏靠底色与内容区区分（必须在加载视图前替换）
        splitView = BorderlessSplitView()
        splitView.isVertical = true
        super.loadView()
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
        // 首次布局把两栏窗口侧栏设为记录宽度（无记录用默认宽度），之后允许用户在最小 / 最大宽度间拖拽
        let width = Self.restoredSidebarWidth()
        if !didSetInitialSidebarWidth, splitView.subviews.count >= 2, splitView.bounds.width > width {
            didSetInitialSidebarWidth = true
            splitView.setPosition(width, ofDividerAt: 0)
        }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        // 初始宽度设定之后的变化才记录，避免把首帧过渡宽度写回
        guard didSetInitialSidebarWidth, let sidebar = splitView.subviews.first else { return }
        Self.saveSidebarWidth(sidebar.frame.width)
    }

    /// 添加不透明侧栏分栏项（避免系统对 `.sidebar` 强制套用浮动毛玻璃透底）
    func addOpaqueSidebarItem<Content: View>(rootView: Content) {
        let sidebarHost = NSHostingView(rootView: rootView)
        sidebarHost.sizingOptions = []
        // 侧栏顶部自行按红绿灯安全区摆放，不再叠加标题栏安全区
        sidebarHost.safeAreaRegions = []
        let railController = NSViewController()
        railController.view = NSView()
        railController.view.pinFullSizeSubview(sidebarHost)
        let rail = NSSplitViewItem(viewController: railController)
        rail.minimumThickness = WindowLayout.sidebarMinWidth
        rail.maximumThickness = WindowLayout.sidebarMaxWidth
        rail.canCollapse = false
        rail.titlebarSeparatorStyle = .none
        // 保持侧栏宽度稳定，窗口缩放时优先调整右侧主区
        rail.holdingPriority = .init(rawValue: 260)
        addSplitViewItem(rail)
    }

    /// 挂载透明穿透的快捷键宿主
    func installShortcutsHost() {
        let shortcuts = PassthroughHostingView(rootView: ShellShortcutsHost(state: state, context: context))
        shortcuts.sizingOptions = []
        view.pinFullSizeSubview(shortcuts)
    }
}

/// 主窗口：侧栏项（三支柱不透明侧栏）+ 右侧主内容区 + 引导页覆盖层
@MainActor
final class MainWindowController: ChatSplitWindowController {
    private let actions: ChatWindowActions
    private let content: MainContentController
    private let detailItem: NSSplitViewItem
    private var onboarding: NSHostingView<AnyView>?

    init(state: AppState, actions: ChatWindowActions) {
        let context = ChatWindowContext(state: state, mode: .main)
        self.actions = actions
        content = MainContentController(state: state, context: context, actions: actions)
        detailItem = NSSplitViewItem(viewController: content)
        super.init(state: state, context: context)
    }

    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        addOpaqueSidebarItem(rootView: MacSidebarPane(state: state, actions: actions))

        // 不画系统标题栏分隔线
        detailItem.titlebarSeparatorStyle = .none
        addSplitViewItem(detailItem)

        installShortcutsHost()
        observeOnboarding()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        onboarding?.frame = view.bounds
    }

    /// 首次启动引导页盖在整个窗口上（完成引导后移除）
    private func observeOnboarding() {
        let needsOnboarding = withObservationTracking {
            state.needsOnboarding
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeOnboarding() }
        }
        if needsOnboarding, onboarding == nil {
            let host = NSHostingView(rootView: AnyView(
                OnboardingView(state: state).background { DS.Surface.pageBackground.allowsHitTesting(false) }
            ))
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

/// 独立窗口外壳：单栏 `NSSplitViewController` 承载对话面板，上下柔化由对话面板自绘渐隐层负责
@MainActor
final class StandaloneWindowController: ChatSplitWindowController {
    private let pane: ConversationPaneController

    init(state: AppState, context: ChatWindowContext, pane: ConversationPaneController) {
        self.pane = pane
        super.init(state: state, context: context)
    }

    required init?(coder _: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        let detail = NSSplitViewItem(viewController: pane)
        // 不画系统标题栏分隔线
        detail.titlebarSeparatorStyle = .none
        addSplitViewItem(detail)
        installShortcutsHost()
    }
}

extension NSView {
    /// 将子视图铺满当前容器四边（窗口外壳多处复用）
    func pinFullSizeSubview(_ subview: NSView) {
        subview.translatesAutoresizingMaskIntoConstraints = false
        addSubview(subview)
        NSLayoutConstraint.activate([
            subview.leadingAnchor.constraint(equalTo: leadingAnchor),
            subview.trailingAnchor.constraint(equalTo: trailingAnchor),
            subview.topAnchor.constraint(equalTo: topAnchor),
            subview.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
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
