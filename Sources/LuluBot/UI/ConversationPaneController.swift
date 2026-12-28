import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 对话面板（主窗口对话目的地与 Bot 独立窗口共用）：
/// 承载共享对话滚动视图、聊天顶栏、输入框、回到底部按钮、录音浮层、轻提示与拖放描边；
/// 上下边缘由自绘非线性渐隐层柔化滚动内容（颜色跟随页面底色，不拦截任何交互）。
@MainActor
final class ConversationPaneController: NSViewController {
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
    /// 顶部渐隐层：覆盖顶栏并向内容区羽化延伸
    private let topFade = EdgeFadeView(edge: .top)
    /// 底部渐隐层：覆盖输入框并向内容区羽化延伸
    private let bottomFade = EdgeFadeView(edge: .bottom)

    init(state: AppState, context: ChatWindowContext, actions: ChatWindowActions) {
        self.state = state
        self.context = context
        self.actions = actions
        deck = TranscriptDeckController(state: state, context: context)
        topBarHost = NSHostingView(rootView: AnyView(ConversationTopBar(state: state, context: context, actions: actions)))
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
        // 渐隐层盖在滚动内容之上、所有顶栏 / 输入框宿主之下
        view.addSubview(topFade)
        view.addSubview(bottomFade)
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
        topFade.translatesAutoresizingMaskIntoConstraints = false
        bottomFade.translatesAutoresizingMaskIntoConstraints = false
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
            // 顶部渐隐层覆盖完整顶栏，并向聊天内容区羽化延伸
            topFade.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            topFade.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            topFade.topAnchor.constraint(equalTo: view.topAnchor),
            topFade.heightAnchor.constraint(equalToConstant: ChatTopBarMetrics.height + WindowLayout.edgeFadeFeather),
            // 底部渐隐层盖住输入框，并随输入框内容增高自动向上延伸羽化带
            bottomFade.leadingAnchor.constraint(equalTo: deck.view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: deck.view.trailingAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFade.topAnchor.constraint(equalTo: composer.topAnchor, constant: -WindowLayout.edgeFadeFeather),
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

    override func viewDidLayout() {
        super.viewDidLayout()
        // 宽度变化时才回写，避免触发多余的 SwiftUI 重算
        let width = deck.view.bounds.width
        if abs(composerWidth.value - width) >= 1 { composerWidth.value = width }
        applyContentInsets()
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
        // 项目独立窗口已在侧栏展示只读提示，聊天区不再重复提示
        let archivedProject: Project? = context.projectWindowState == nil ? context.target.flatMap { target in
            context.connection?.session.mirror.project(for: target.thread).flatMap { $0.status != .active ? $0 : nil }
        } : nil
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
