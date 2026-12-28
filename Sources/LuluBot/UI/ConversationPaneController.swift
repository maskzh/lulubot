import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 对话面板（主窗口对话目的地与 Bot 独立窗口共用）：
/// 承载共享对话滚动视图、聊天顶栏、输入框、回到底部按钮、录音浮层、轻提示与拖放描边；
/// 软虚化由所属 `NSSplitViewItem` 上下各挂一个 1pt 占位附属视图触发生成，虚化范围跟随内容内边距（顶栏、输入框高度）。
@MainActor
final class ConversationPaneController: NSViewController {
    /// 私有滚动口袋样式：1 为 soft（公开接口只能直接出 hard 效果）
    static let softPocketStyle = 1
    /// 私有滚动口袋的边：0 顶部、1 底部
    static let pocketEdges = [0, 1]
    /// 上下占位附属视图高度：为 0 时系统关掉该侧虚化；跟随输入框变高时系统改走玻璃样式口袋，
    /// 该样式在这里算出非法尺寸（NaN / inf）而不显示，所以固定 1pt
    static let scrollAccessoryHeight: CGFloat = 1

    private let state: AppState
    private let context: ChatWindowContext
    private let actions: ChatWindowActions
    private let deck: TranscriptDeckController
    private let topBarHost: NSHostingView<AnyView>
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
    /// 上一次渲染的聊天顶栏项目键（nil 为普通会话顶栏），用于避免重复重建 SwiftUI 根视图
    private var topBarProjectKey: String?

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        self.context = context
        self.actions = actions
        deck = TranscriptDeckController(state: state, context: context)
        let initialProjectHome = context.projectHomeRef
        topBarProjectKey = initialProjectHome?.compositeKey
        if initialProjectHome != nil {
            topBarHost = NSHostingView(rootView: AnyView(ProjectTopBar(state: state, context: context, actions: actions)))
        } else {
            topBarHost = NSHostingView(rootView: AnyView(ConversationTopBar(state: state, context: context, actions: actions)))
        }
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
        topBarHost.sizingOptions = []
        // 顶栏自己按 DS 边距摆放，不再让出标题栏与窗口圆角的安全区
        topBarHost.safeAreaRegions = []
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
        view = NSView()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(deck)
        deck.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(deck.view)
        composer.sizingOptions = [.intrinsicContentSize]
        // 输入框自带 DS 边距，不再叠加窗口圆角安全区
        composer.safeAreaRegions = []
        dropRing.isHidden = true
        view.addSubview(topBarHost)
        view.addSubview(composer)
        view.addSubview(jumpButtonHost)
        view.addSubview(voiceHUDHost)
        view.addSubview(toastHost)
        view.addSubview(dropRing)
        // 顶栏、输入框与拖放描边用约束贴住对话区，跟随布局变化
        topBarHost.translatesAutoresizingMaskIntoConstraints = false
        composer.translatesAutoresizingMaskIntoConstraints = false
        jumpButtonHost.translatesAutoresizingMaskIntoConstraints = false
        voiceHUDHost.translatesAutoresizingMaskIntoConstraints = false
        toastHost.translatesAutoresizingMaskIntoConstraints = false
        dropRing.translatesAutoresizingMaskIntoConstraints = false
        let inset = DS.Spacing.xxs
        NSLayoutConstraint.activate([
            deck.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            deck.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            deck.view.topAnchor.constraint(equalTo: view.topAnchor),
            deck.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            topBarHost.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            topBarHost.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            topBarHost.topAnchor.constraint(equalTo: view.topAnchor),
            topBarHost.heightAnchor.constraint(equalToConstant: ChatTopBarMetrics.height),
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
            toastHost.topAnchor.constraint(equalTo: topBarHost.bottomAnchor),
            toastHost.heightAnchor.constraint(equalToConstant: ChatToastPane.height),
            dropRing.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor, constant: inset),
            dropRing.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor, constant: -inset),
            dropRing.topAnchor.constraint(equalTo: deck.view.topAnchor, constant: inset),
            dropRing.bottomAnchor.constraint(equalTo: deck.view.bottomAnchor, constant: -inset),
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        applySoftPockets()
        observeTopBar()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // 宽度变化时才回写，避免触发多余的 SwiftUI 重算
        let width = deck.view.bounds.width
        if abs(composerWidth.value - width) >= 1 { composerWidth.value = width }
        // 布局变化（如输入框变高改了内边距）可能重建口袋，样式要跟着重设
        applySoftPockets()
        applyContentInsets()
    }

    /// 重新应用滚动边缘虚化与内容内边距（主窗口从其他目的地切回对话时调用）
    func refreshSoftPockets() {
        applySoftPockets()
        applyContentInsets()
    }

    /// 监听项目上下文：项目内会话沿用项目顶栏（返回项目主页 + 项目胶囊 + 新建会话 / 项目信息）
    private func observeTopBar() {
        guard !context.isStandalone else { return }
        let projectHome = withObservationTracking {
            state.mainProjectHome
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeTopBar() }
        }
        updateTopBar(projectHome: projectHome)
    }

    /// 项目上下文变化时切换顶栏根视图
    private func updateTopBar(projectHome: ProjectHomeRef?) {
        let key = projectHome?.compositeKey
        guard key != topBarProjectKey else { return }
        topBarProjectKey = key
        if projectHome != nil {
            topBarHost.rootView = AnyView(ProjectTopBar(state: state, context: context, actions: actions))
        } else {
            topBarHost.rootView = AnyView(ConversationTopBar(state: state, context: context, actions: actions))
        }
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

    /// 内容与滚动条夹在顶栏下沿和输入框上沿之间
    private func applyContentInsets() {
        let insets = NSEdgeInsets(top: ChatTopBarMetrics.height, left: 0, bottom: composer.frame.height, right: 0)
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

    /// 附属视图：1pt 占位，只让系统在这一侧生成滚动边缘虚化
    static func makeScrollAccessory() -> NSSplitViewItemAccessoryViewController {
        let accessoryView = NSView()
        accessoryView.translatesAutoresizingMaskIntoConstraints = false
        accessoryView.heightAnchor.constraint(equalToConstant: scrollAccessoryHeight).isActive = true
        let controller = NSSplitViewItemAccessoryViewController()
        controller.view = accessoryView
        if #available(macOS 26.1, *) { controller.preferredScrollEdgeEffectStyle = .soft }
        // 系统按「标题栏 + 附属视图 + 留白」推算的边距与顶栏、输入框不一致，改由 applyContentInsets 设置
        controller.automaticallyAppliesContentInsets = false
        return controller
    }
}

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
