import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI

/// 聊天窗口外壳（主窗口与 Bot 独立窗口共用）：
/// - 窗口内容是 `NSSplitViewController`：侧栏项托管头像栏，对话区是共享 `NSScrollView`（切换会话时换表格）。
/// - 对话区上下各挂一个 1pt 高的占位附属视图，系统据此生成滚动边缘虚化；虚化范围跟随内容内边距（顶栏、输入框高度）；
///   嵌在 SwiftUI 里的滚动视图拿不到这个效果，所以外壳必须是 AppKit。
/// - 顶栏盖在标题栏一行，是对话区上方一块尺寸刚好的 SwiftUI 视图；往外弹的浮层走 `anchoredPanel` 子窗口（菜单用原生 `NSMenu`）。
enum ChatShell {
    /// 主窗口：侧栏 + 当前选中的会话
    @MainActor
    static func mainController(state: AppState, actions: ChatWindowActions) -> NSViewController {
        ChatShellController(state: state, context: ChatWindowContext(state: state, standaloneRef: nil), actions: actions)
    }

    /// 独立窗口：固定一个跨服会话，无侧栏
    @MainActor
    static func standaloneController(state: AppState, conversationRef: ConversationRef, actions: ChatWindowActions) -> NSViewController {
        ChatShellController(state: state, context: ChatWindowContext(state: state, standaloneRef: conversationRef), actions: actions)
    }
}

@MainActor
private final class ChatShellController: NSSplitViewController {
    /// 私有滚动口袋样式：1 为 soft（公开接口只能直接出 hard 效果）
    private static let softPocketStyle = 1
    /// 私有滚动口袋的边：0 顶部、1 底部
    private static let pocketEdges = [0, 1]
    /// 上下占位附属视图高度：为 0 时系统关掉该侧虚化；跟随输入框变高时系统改走玻璃样式口袋，
    /// 该样式在这里算出非法尺寸（NaN / inf）而不显示，所以固定 1pt
    private static let accessoryHeight: CGFloat = 1

    private let state: AppState
    private let context: ChatWindowContext
    private let actions: ChatWindowActions
    private let deck: TranscriptDeckController
    private let topBar: NSHostingView<ChatTopBarPane>
    private let composer: NSHostingView<ChatComposerPane>
    /// 输入框实际宽度，回传给 SwiftUI 让 intrinsic 高度按实际宽度测量
    private let composerWidth: ComposerWidth
    /// 「回到底部」按钮：摆在输入框上方，不随内容滚动
    private let jumpButtonHost = JumpButtonHostingView(rootView: AnyView(EmptyView()))
    /// 录音浮层：摆在输入框上方，只在录音时接收点击
    private let voiceHUDHost = JumpButtonHostingView(rootView: AnyView(EmptyView()))
    /// 轻提示：挂在顶栏下方居中，不接收点击
    private let toastHost: PassthroughHostingView<ChatToastPane>
    private let dropRing = DropRingView()
    private var onboarding: NSHostingView<AnyView>?
    /// 主窗口项目主页宿主（覆盖在对话区上方，仅在主区停留在项目主页时显示）
    private var projectHomeHost: NSHostingView<AnyView>?
    /// 上一次渲染的「服务器|项目」键，用于避免重复重建 SwiftUI 根视图
    private var projectHomeKey: String?

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        self.context = context
        self.actions = actions
        deck = TranscriptDeckController(state: state, context: context)
        topBar = NSHostingView(rootView: ChatTopBarPane(state: state, context: context, actions: actions))
        let composerWidth = ComposerWidth()
        self.composerWidth = composerWidth
        composer = NSHostingView(rootView: ChatComposerPane(state: state, context: context, actions: actions, width: composerWidth))
        toastHost = PassthroughHostingView(rootView: ChatToastPane(state: state, context: context))
        super.init(nibName: nil, bundle: nil)
        toastHost.allowsHitTesting = { [weak self] in
            guard let self else { return false }
            return self.context.remoteFiles.activeDownload != nil
        }
        toastHost.sizingOptions = []
        toastHost.safeAreaRegions = []
        topBar.sizingOptions = []
        // 顶栏自己按 DS 边距摆放，不再让出标题栏与窗口圆角的安全区
        topBar.safeAreaRegions = []
        deck.onDropTargetChange = { [weak self] in self?.dropRing.isHidden = !$0 }
        deck.onActiveControllerChange = { [weak self] in self?.showJumpButton(for: $0) }
        jumpButtonHost.sizingOptions = [.intrinsicContentSize]
        voiceHUDHost.rootView = AnyView(ChatVoiceHUDPane(state: state, context: context))
        // 固定整行高度（不按内容缩放）：浮层消失动画才能在原位播完，不会闪到别处
        voiceHUDHost.sizingOptions = []
        voiceHUDHost.isActive = { [weak state] in state?.voiceInput.isRecording ?? false }
        jumpButtonHost.safeAreaRegions = []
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
        if !context.isStandalone {
            let railController = NSHostingController(rootView: ChatRailPane(state: state, actions: actions))
            railController.sizingOptions = []
            let rail = NSSplitViewItem(sidebarWithViewController: railController)
            rail.minimumThickness = WindowLayout.railWidth
            rail.maximumThickness = WindowLayout.railWidth
            rail.canCollapse = false
            addSplitViewItem(rail)
        }
        let detail = NSSplitViewItem(viewController: deck)
        // 上下附属视图只占位（放真实内容会让系统虚化变成硬边），顶栏与输入框叠在对话区上方
        detail.addTopAlignedAccessoryViewController(accessory())
        detail.addBottomAlignedAccessoryViewController(accessory())
        composer.sizingOptions = [.intrinsicContentSize]
        // 输入框自带 DS 边距，不再叠加窗口圆角安全区
        composer.safeAreaRegions = []
        // 附属视图上下不画系统分隔线，只保留滚动边缘虚化
        detail.titlebarSeparatorStyle = .none
        addSplitViewItem(detail)

        if !context.isStandalone {
            let home = NSHostingView(rootView: AnyView(EmptyView()))
            home.sizingOptions = []
            home.safeAreaRegions = []
            home.isHidden = true
            view.addSubview(home)
            projectHomeHost = home
        }

        dropRing.isHidden = true
        view.addSubview(topBar)
        view.addSubview(composer)
        view.addSubview(jumpButtonHost)
        view.addSubview(voiceHUDHost)
        view.addSubview(toastHost)
        view.addSubview(dropRing)
        // 顶栏、输入框与拖放描边用约束贴住对话区，跟随分栏布局变化
        topBar.translatesAutoresizingMaskIntoConstraints = false
        composer.translatesAutoresizingMaskIntoConstraints = false
        jumpButtonHost.translatesAutoresizingMaskIntoConstraints = false
        voiceHUDHost.translatesAutoresizingMaskIntoConstraints = false
        toastHost.translatesAutoresizingMaskIntoConstraints = false
        dropRing.translatesAutoresizingMaskIntoConstraints = false
        let inset = DS.Spacing.xxs
        NSLayoutConstraint.activate([
            topBar.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            topBar.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            topBar.topAnchor.constraint(equalTo: view.topAnchor),
            topBar.heightAnchor.constraint(equalToConstant: ChatTopBarPane.height),
            composer.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            composer.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            composer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            // 回到底部按钮贴在输入框上方居中（与原先对话区底部浮层位置一致）
            jumpButtonHost.centerXAnchor.constraint(equalTo: deck.view.centerXAnchor),
            jumpButtonHost.bottomAnchor.constraint(equalTo: composer.topAnchor),
            // 录音浮层同样贴在输入框上方居中，盖在回到底部按钮之上
            voiceHUDHost.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            voiceHUDHost.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            voiceHUDHost.heightAnchor.constraint(equalToConstant: DS.Control.capsuleHeight + DS.Spacing.md),
            voiceHUDHost.bottomAnchor.constraint(equalTo: composer.topAnchor),
            // 轻提示区横跨对话区、紧贴顶栏下方，提示在其中顶部居中
            toastHost.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            toastHost.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            toastHost.topAnchor.constraint(equalTo: topBar.bottomAnchor),
            toastHost.heightAnchor.constraint(equalToConstant: ChatToastPane.height),
            dropRing.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor, constant: inset),
            dropRing.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor, constant: -inset),
            dropRing.topAnchor.constraint(equalTo: deck.view.topAnchor, constant: inset),
            dropRing.bottomAnchor.constraint(equalTo: deck.view.bottomAnchor, constant: -inset),
        ])
        if let projectHomeHost {
            projectHomeHost.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                projectHomeHost.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
                projectHomeHost.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
                projectHomeHost.topAnchor.constraint(equalTo: view.topAnchor, constant: ChatTopBarPane.height),
                projectHomeHost.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        observeOnboarding()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applySoftPockets()
        observeProjectHome()
    }

    /// 监听主区目的地：切换时显示 / 隐藏主区宿主（项目主页或制品页）并重建对应根视图
    private func observeProjectHome() {
        guard !context.isStandalone, let projectHomeHost else { return }
        let destination = withObservationTracking {
            state.mainDestination
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeProjectHome() }
        }
        switch destination {
        case .conversation:
            hideMainAreaHost()
        case .artifacts:
            if projectHomeKey != "artifacts" {
                projectHomeKey = "artifacts"
                projectHomeHost.rootView = AnyView(ArtifactsMacView(state: state))
            }
            projectHomeHost.isHidden = false
            showJumpButton(for: nil)
        case .projectHome(let home):
            guard let connection = state.pool.connection(for: home.serverId),
                  connection.session.mirror.project(id: home.projectId) != nil else {
                hideMainAreaHost()
                return
            }
            if projectHomeKey != home.compositeKey {
                projectHomeKey = home.compositeKey
                connection.session.discardDraftThreads(projectId: home.projectId)
                projectHomeHost.rootView = AnyView(
                    ChatProjectHomeHostView(state: state, connection: connection, projectId: home.projectId)
                )
            }
            projectHomeHost.isHidden = false
            showJumpButton(for: nil)
        }
    }

    /// 隐藏主区宿主并清空根视图
    private func hideMainAreaHost() {
        guard let projectHomeHost else { return }
        projectHomeHost.isHidden = true
        projectHomeKey = nil
        projectHomeHost.rootView = AnyView(EmptyView())
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // 宽度变化时才回写，避免触发多余的 SwiftUI 重算
        let width = deck.view.bounds.width
        if abs(composerWidth.value - width) >= 1 { composerWidth.value = width }
        // 布局变化（如输入框变高改了内边距）可能重建口袋，样式要跟着重设
        applySoftPockets()
        applyContentInsets()
        onboarding?.frame = view.bounds
    }

    /// 回到底部按钮跟随当前会话（没有会话时隐藏）
    private func showJumpButton(for controller: TranscriptTableController?) {
        guard let controller else {
            jumpButtonHost.rootView = AnyView(EmptyView())
            jumpButtonHost.isActive = { false }
            return
        }
        jumpButtonHost.rootView = AnyView(JumpToBottomButtonHost(state: state, controller: controller))
        jumpButtonHost.isActive = { [weak controller] in controller?.scrollDriver.scrollAwayState.isAway ?? false }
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

    /// 附属视图：1pt 占位，只让系统在这一侧生成滚动边缘虚化
    private func accessory() -> NSSplitViewItemAccessoryViewController {
        let view = NSView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.heightAnchor.constraint(equalToConstant: Self.accessoryHeight).isActive = true
        let controller = NSSplitViewItemAccessoryViewController()
        controller.view = view
        if #available(macOS 26.1, *) { controller.preferredScrollEdgeEffectStyle = .soft }
        // 系统按「标题栏 + 附属视图 + 留白」推算的边距与顶栏、输入框不一致，改由 applyContentInsets 设置
        controller.automaticallyAppliesContentInsets = false
        return controller
    }

    /// 内容与滚动条夹在顶栏下沿和输入框上沿之间（与原先 safeAreaBar 一致）
    private func applyContentInsets() {
        let insets = NSEdgeInsets(top: ChatTopBarPane.height, left: 0, bottom: composer.frame.height, right: 0)
        let scrollView = deck.scrollView
        guard scrollView.contentInsets.top != insets.top || scrollView.contentInsets.bottom != insets.bottom else { return }
        scrollView.contentInsets = insets
        deck.view.needsLayout = true
    }

    /// 私有接口：把上下口袋设成 soft 样式（与 SwiftUI `List` 的效果一致）；系统去掉该接口时退回公开的 hard 样式
    private func applySoftPockets() {
        let scrollView = deck.scrollView
        let selector = NSSelectorFromString("setScrollPocketStyle:onEdge:")
        guard scrollView.responds(to: selector) else { return }
        typealias SetStyle = @convention(c) (AnyObject, Selector, Int, Int) -> Void
        let setStyle = unsafeBitCast(scrollView.method(for: selector), to: SetStyle.self)
        for edge in Self.pocketEdges {
            setStyle(scrollView, selector, Self.softPocketStyle, edge)
        }
    }
}

/// 不画分隔线的分栏视图
private final class BorderlessSplitView: NSSplitView {
    // 常量不需要主线程隔离：AppKit 在标题栏布局里调用它时，隔离检查会在运行时崩溃
    nonisolated override var dividerThickness: CGFloat { 0 }
}

/// 文件拖到对话区上方时的品牌色描边（不拦截点击与拖放）
private final class DropRingView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = DS.Radius.lg
        layer?.cornerCurve = .continuous
        layer?.borderWidth = DS.Stroke.dropRing
    }

    required init?(coder _: NSCoder) { nil }

    override func hitTest(_: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        super.updateLayer()
        layer?.borderColor = NSColor(BrandTheme.accent).cgColor
    }
}

/// 对话区：一个共享滚动视图，按 LRU 保活多个会话的表格，切换会话只换 `documentView`
@MainActor
private final class TranscriptDeckController: NSViewController {
    let scrollView = TranscriptScrollView()
    var onDropTargetChange: (Bool) -> Void = { _ in }
    private let state: AppState
    private let context: ChatWindowContext
    private var pool = ConversationMountPool()
    private var controllers: [String: TranscriptTableController] = [:]
    private var activeKey: String?
    private var activeRef: ConversationRef?
    /// 当前会话切换时通知窗口外壳（更新回到底部按钮）
    var onActiveControllerChange: (TranscriptTableController?) -> Void = { _ in }
    /// 没有会话时的空状态（侧栏空 / 独立窗口的会话已删除）
    private lazy var placeholder: NSHostingView<AnyView> = {
        let host = NSHostingView(rootView: AnyView(
            ContentUnavailableView(
                context.isStandalone ? L("对话已不存在", "Conversation No Longer Exists") : L("没有 Bot", "No Bots"),
                systemImage: context.isStandalone ? "person.slash" : "person.2"
            )
        ))
        host.sizingOptions = []
        return host
    }()

    init(state: AppState, context: ChatWindowContext) {
        self.state = state
        self.context = context
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder _: NSCoder) { nil }

    override func loadView() {
        // 系统不透明窗口底色，滚动边缘虚化在其上生效
        scrollView.drawsBackground = true
        scrollView.backgroundColor = DS.Surface.pageBackgroundNSColor
        scrollView.hasVerticalScroller = true
        // 内边距由外壳按顶栏与输入框高度设置
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.postsFrameChangedNotifications = true
        scrollView.onDropTargetChange = { [weak self] in self?.onDropTargetChange($0) }
        scrollView.onDrop = { [weak self] urls in
            guard let self else { return }
            self.state.addDroppedURLs(urls, for: self.activeRef)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(frameDidChange), name: NSView.frameDidChangeNotification, object: scrollView)
        view = scrollView
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        observeActiveConversation()
        observeLiveConversations()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // 附属视图撑开的内容内边距在布局时才定下来，贴底要按最终内边距重算
        activeController?.layoutDidChange()
        layoutOverlays()
    }

    /// 空状态铺满可见区域
    private func layoutOverlays() {
        let insets = scrollView.contentView.contentInsets
        if scrollView.documentView === placeholder {
            placeholder.frame = NSRect(
                x: 0, y: 0,
                width: scrollView.contentView.bounds.width,
                height: max(0, scrollView.contentView.bounds.height - insets.top - insets.bottom)
            )
        }
    }

    private var activeController: TranscriptTableController? {
        activeKey.flatMap { controllers[$0] }
    }

    private func observeActiveConversation() {
        let ref = withObservationTracking {
            _ = context.target?.id
            return context.ref
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeActiveConversation() }
        }
        activate(ref)
    }

    /// 会话被删除时释放对应表格
    private func observeLiveConversations() {
        let liveKeys = withObservationTracking {
            Set(state.sortedConnections.flatMap { connection -> [String] in
                let mirror = connection.session.mirror
                return mirror.threads.map { thread in
                    ConversationRef(serverId: connection.id, conversationId: thread.id).compositeKey
                }
            })
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeLiveConversations() }
        }
        for key in pool.prune(keeping: liveKeys) {
            controllers.removeValue(forKey: key)
        }
    }

    private func activate(_ ref: ConversationRef?) {
        guard let ref, let connection = state.connection(for: ref), connection.session.mirror.target(for: ref.conversationId) != nil else {
            guard activeKey != nil || scrollView.documentView == nil else { return }
            activeController?.detach()
            activeKey = nil
            activeRef = nil
            onActiveControllerChange(nil)
            scrollView.documentView = placeholder
            layoutOverlays()
            return
        }
        let key = ref.compositeKey
        guard key != activeKey || scrollView.documentView == nil else { return }
        activeController?.detach()
        activeKey = key
        activeRef = ref
        for evicted in pool.touch(key) {
            controllers.removeValue(forKey: evicted)
        }
        let controller = controllers[key] ?? TranscriptTableController(state: state, ref: ref, connection: connection)
        controllers[key] = controller
        controller.attach(to: scrollView)
        onActiveControllerChange(controller)
        layoutOverlays()
    }

    @objc private func frameDidChange() {
        activeController?.layoutDidChange()
        layoutOverlays()
    }
}

/// 回到底部按钮的宿主：按钮隐藏时不拦截点击（宿主视图对空白处也会返回自己）
/// 不接收点击的托管视图：盖在对话区上方时点击与滚动都落到下面的表格；`allowsHitTesting` 为真时才开放交互（如取消下载）
final class PassthroughHostingView<Content: View>: NSHostingView<Content> {
    var allowsHitTesting: () -> Bool = { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        allowsHitTesting() ? super.hitTest(point) : nil
    }
}

/// 聊天页顶部的轻提示与远程下载加载胶囊（与 iOS 同款 `ToastCapsule` / `RemoteDownloadToast`，从顶部滑入）
struct ChatToastPane: View {
    /// 轻提示区高度：容纳两行提示，超出部分不裁切
    static let height: CGFloat = DS.Control.capsuleHeight * 2

    let state: AppState
    let context: ChatWindowContext

    var body: some View {
        let remoteFiles = context.remoteFiles
        let download = remoteFiles.activeDownload
        let toast = context.connection?.session.toast(visibleIn: context.target?.id)
        let archivedProject = context.target.flatMap { target in
            context.connection?.session.mirror.project(for: target.thread).flatMap { $0.status != .active ? $0 : nil }
        }
        VStack(spacing: DS.Spacing.md) {
            if let archivedProject {
                ProjectReadOnlyNotice(project: archivedProject)
                    .padding(.horizontal, DS.Spacing.xxl)
            }
            if let download {
                RemoteDownloadToast(download) {
                    remoteFiles.cancelActiveDownload()
                }
                .padding(.horizontal, DS.Spacing.xxl)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
            if let toast {
                ToastCapsule(toast)
                    .allowsHitTesting(false)
                    .padding(.horizontal, DS.Spacing.xxl)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(DS.Motion.standard, value: download)
        .animation(DS.Motion.standard, value: toast)
    }
}

final class JumpButtonHostingView: NSHostingView<AnyView> {
    var isActive: () -> Bool = { false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        isActive() ? super.hitTest(point) : nil
    }
}

/// 回到底部按钮：只订阅当前会话的滚离状态与未读数
private struct JumpToBottomButtonHost: View {
    let state: AppState
    let controller: TranscriptTableController

    var body: some View {
        let scrollAway = controller.scrollDriver.scrollAwayState
        TranscriptJumpToBottomButton(
            isVisible: scrollAway.isAway,
            unreadCount: scrollAway.isAway ? state.unreadCount(for: controller.ref) : 0
        ) {
            controller.scrollToBottomFromUserButton()
        }
    }
}

/// 对话区滚动视图：接收拖入的文件、图片与链接
private final class TranscriptScrollView: NSScrollView {
    var onDropTargetChange: (Bool) -> Void = { _ in }
    var onDrop: ([URL]) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .URL, .tiff, .png])
    }

    required init?(coder _: NSCoder) { nil }

    override func draggingEntered(_: NSDraggingInfo) -> NSDragOperation {
        onDropTargetChange(true)
        return .copy
    }

    override func draggingExited(_: NSDraggingInfo?) {
        onDropTargetChange(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDropTargetChange(false)
        let urls = Self.droppedURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onDrop(urls)
        return true
    }

    /// 优先文件，其次图片（存成临时 PNG），最后链接
    private static func droppedURLs(from pasteboard: NSPasteboard) -> [URL] {
        if let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty {
            return files
        }
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("dropped-\(UUID().uuidString.prefix(6)).png")
            if (try? png.write(to: tempURL, options: .atomic)) != nil { return [tempURL] }
        }
        return pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL] ?? []
    }
}
