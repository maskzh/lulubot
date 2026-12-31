import AVFoundation
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 相机拍照图片的编码参数
private enum CameraPhotoEncoding {
    /// 相机照片编码为 JPEG 时的压缩质量（0...1）
    static let jpegCompressionQuality: CGFloat = 0.85
}

/// 原生 iOS 对话页控制器（直接压入 `ConversationNavigationHost` 的 `UINavigationController`）：
/// - 消息流：`ChatTranscriptCollectionController`（原生 `UICollectionView` + `TranscriptScrollEngine`）
/// - 底部栏：独立 `UIHostingController<ChatBottomDock>`，原生锚定 `view.keyboardLayoutGuide.topAnchor`，
///   配 `UIScrollEdgeElementContainerInteraction` 驱动底部柔边虚化，键盘与多行变化单路径同步 `contentInset.bottom`
/// - 顶栏：原生 `navigationItem.titleView` 无底色会话标题 + `rightBarButtonItem` 菜单
@MainActor
final class ChatViewController: UIViewController, PHPickerViewControllerDelegate, UIDocumentPickerDelegate, UIImagePickerControllerDelegate, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_DETAIL 让打开的会话直接进入详细信息（截图验收用）
    private static var debugShowsDetail: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_DETAIL"] != nil
        #else
        false
        #endif
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_SHOW_THREADS 为 1 时打开普通单聊后自动拉起话题切换 Sheet（截图验收用）
    private static var debugShowsThreads: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SHOW_THREADS"] == "1"
        #else
        false
        #endif
    }

    let session: EngineSession
    let models: ConversationModels
    let serverId: String
    let conversationId: String
    private let onOpenDetail: () -> Void
    /// 切到指定话题（由导航宿主替换栈顶聊天页）
    private let onSelectThread: (String) -> Void

    /// 当前会话的跨服引用
    var ref: ConversationRef { ConversationRef(serverId: serverId, conversationId: conversationId) }

    private var dynamicTypeSize: DynamicTypeSize
    private let focusBridge = ChatComposerFocusBridge()
    private let transcriptController: ChatTranscriptCollectionController
    private let mentionOverlayController: ChatMentionOverlayController
    private var dockHost: UIHostingController<AnyView>!
    private var dockHeightConstraint: NSLayoutConstraint!
    private var titleHost: UIHostingController<AnyView>!
    /// 顶栏标题长按手势：项目/系统后台话题禁用，仅私聊可打开话题列表
    private var titleLongPress: UILongPressGestureRecognizer?
    /// 上一次同步的标题长按可用性（仅在翻转时重建标题视图，避免无谓刷新）
    private var lastAllowsThreadSwitching: Bool?
    /// 顶栏标题可用最大宽度（导航栏宽度扣除左右按钮安全区）
    private var titleMaxWidth: CGFloat = 0
    private var jumpButtonHost: UIHostingController<AnyView>!
    /// 录音浮层：独立浮在输入栏上方，不占输入栏布局（避免出现时输入框跳动）
    /// 录音浮层宿主（点按录音时显示在输入栏上方，带 ✕ 取消按钮）
    private var voiceHUDHost: UIHostingController<AnyView>!
    /// 长按说话全屏沉浸式浮层宿主（微信风格，永远不拦截触摸，保证长按手势不断）
    private var voiceHoldOverlayHost: UIHostingController<AnyView>!
    /// 语音输入（话筒按钮点按录音、输入框按住说话共用）
    private let voice = VoiceInputController.makeForIOS()

    private var isObservingTarget = false
    private var isObservingReadState = false
    private var hasTriggeredDebugDetail = false
    /// 调试构建：是否已触发过自动打开话题切换 Sheet
    private var hasTriggeredDebugThreads = false
    private var lastTargetExisted = true
    /// 上一次构建右上角菜单时的状态（避免重复重建，同时响应草稿转正、项目归档或连接变化）
    private var lastMenuState: (showsRex: Bool, status: ServerConnectionStatus, isDefaultThread: Bool, canRename: Bool, canComplete: Bool)?
    /// 已归档项目只读提示浮层宿主（仅只读项目存在）
    private var readOnlyNoticeHost: UIHostingController<AnyView>?
    /// 当前聊天页只读项目的状态（区分归档中与已归档，以便文案实时刷新；活跃或非项目为 nil）
    private var lastReadOnlyProjectStatus: ProjectStatus?
    /// 当前是否处于导航栈后台预挂载预热阶段（预热绝不可触发自动已读）
    private var isPrewarming = false
    /// 当前页面是否正处于屏幕可见状态（viewDidAppear 至 viewWillDisappear 之间）
    private var isVisibleOnScreen = false
    /// 前台激活态（避免切到后台或控制中心时误消未读）
    private var isAppActive = UIApplication.shared.applicationState == .active
    private var appLifecycleObservers: [NSObjectProtocol] = []

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    init(
        session: EngineSession,
        models: ConversationModels,
        serverId: String,
        conversationId: String,
        dynamicTypeSize: DynamicTypeSize,
        onOpenDetail: @escaping () -> Void,
        onSelectThread: @escaping (String) -> Void
    ) {
        self.session = session
        self.models = models
        self.serverId = serverId
        self.conversationId = conversationId
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenDetail = onOpenDetail
        self.onSelectThread = onSelectThread
        self.transcriptController = ChatTranscriptCollectionController(
            session: session,
            serverId: serverId,
            conversationId: conversationId,
            model: models.model(for: conversationId),
            dynamicTypeSize: dynamicTypeSize
        )
        self.mentionOverlayController = ChatMentionOverlayController(
            session: session,
            conversationId: conversationId,
            focusBridge: focusBridge,
            dynamicTypeSize: dynamicTypeSize
        )
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = DS.Surface.pageBackgroundUIColor

        setupNavigationBar()
        setupTranscript()
        setupBottomDock()
        mentionOverlayController.attachOwner(self, dockView: dockHost.view)
        setupJumpButton()
        syncTargetAvailability()
        startObservingTarget()
        setupAppLifecycleObservers()
        startObservingReadState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if !isPrewarming {
            isVisibleOnScreen = true
            isAppActive = UIApplication.shared.applicationState == .active
            syncReadState()
            mentionOverlayController.setVisibleOnScreen(true)
            triggerDebugThreadsIfNeeded()
            triggerDebugDetailIfNeeded()
        }
    }

    /// 打开 Bot 详情 Sheet：`.pageSheet` 不触发聊天页 viewWillDisappear，先收起键盘并取消未结束的录音
    private func openDetail() {
        voice.cancel()
        view.endEditing(true)
        onOpenDetail()
    }

    /// 调试构建：按环境变量在推入转场完成后自动弹出 Bot 详情 Sheet（截图验收用）
    private func triggerDebugDetailIfNeeded() {
        guard !hasTriggeredDebugDetail, Self.debugShowsDetail else { return }
        hasTriggeredDebugDetail = true
        DispatchQueue.main.async { [weak self] in
            self?.openDetail()
        }
    }

    /// 调试构建：按环境变量自动打开普通单聊的话题切换 Sheet（截图验收用）
    private func triggerDebugThreadsIfNeeded() {
        guard !hasTriggeredDebugThreads, Self.debugShowsThreads,
              mirror.target(for: conversationId) != nil,
              let thread = mirror.thread(id: conversationId),
              mirror.project(for: thread) == nil else { return }
        hasTriggeredDebugThreads = true
        DispatchQueue.main.async { [weak self] in
            self?.presentThreadSwitcher()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // 离开聊天页时丢弃未结束的录音
        voice.cancel()
        isVisibleOnScreen = false
        syncReadState()
        mentionOverlayController.setVisibleOnScreen(false)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { [weak self] _ in
            self?.mentionOverlayController.updateLayout()
        } completion: { [weak self] _ in
            self?.mentionOverlayController.updateLayout()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        syncTitleMaxWidth()
        guard dockHost.view.superview === view, !dockHost.view.isHidden else {
            transcriptController.updateBottomOverlayHeight(0)
            mentionOverlayController.updateLayout()
            return
        }
        // 在 UIKit 布局/键盘动画事务内单一路径同步底栏（含键盘）占据高度，零竞态零瞬移
        let overlayHeight = max(0, view.bounds.maxY - dockHost.view.frame.minY)
        transcriptController.updateBottomOverlayHeight(overlayHeight)
        mentionOverlayController.updateLayout()
    }

    /// 供 `ConversationNavigationHost` 在空闲预热与正式推入切换时通知列表状态
    func setPrewarming(_ prewarming: Bool) {
        isPrewarming = prewarming
        if prewarming {
            isVisibleOnScreen = false
            syncReadState()
        }
        mentionOverlayController.setPrewarming(prewarming)
        transcriptController.markPrewarming(prewarming)
    }

    /// 搜索定位：滚动到目标消息并短暂闪烁（目标在更早历史里时自动回拉）
    func jump(to target: TranscriptJumpTarget) {
        transcriptController.jump(to: target)
    }

    /// 系统动态字号变化：更新预编译字号缓存与全部子视图字号环境
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        models.invalidateRendering(chatFontSize: ChatTranscriptCollectionController.chatFontSize)
        transcriptController.updateDynamicTypeSize(next)
        mentionOverlayController.updateDynamicTypeSize(next)
        guard isViewLoaded else { return }
        dockHost.rootView = makeDockRootView()
        titleHost.rootView = makeTitleRootView()
        jumpButtonHost.rootView = makeJumpButtonRootView()
    }

    // MARK: - 子视图搭建

    private func setupNavigationBar() {
        titleHost = UIHostingController(rootView: makeTitleRootView())
        titleHost.sizingOptions = [.intrinsicContentSize]
        titleHost.safeAreaRegions = []
        titleHost.view.backgroundColor = .clear
        navigationItem.titleView = titleHost.view
        // 标题不套 SwiftUI Button，用 UIKit 手势识别短按 / 长按，命中区域覆盖整块标题
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleTitleLongPress(_:)))
        longPress.minimumPressDuration = SessionHeaderGestureMetrics.longPressDuration
        longPress.delegate = self
        self.titleLongPress = longPress
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTitleTap))
        tap.require(toFail: longPress)
        tap.delegate = self
        titleHost.view.addGestureRecognizer(longPress)
        titleHost.view.addGestureRecognizer(tap)
        syncTitleLongPressAvailability()
        refreshTrailingMenu()
    }

    /// 同步标题长按可用性：项目话题与系统后台话题不提供话题切换入口；可用性翻转时重建标题视图以同步辅助功能动作
    private func syncTitleLongPressAvailability() {
        let allowed = mirror.allowsThreadSwitching(threadId: conversationId)
        titleLongPress?.isEnabled = allowed
        defer { lastAllowsThreadSwitching = allowed }
        guard let lastAllowed = lastAllowsThreadSwitching, lastAllowed != allowed,
              isViewLoaded, titleHost != nil else { return }
        titleHost.rootView = makeTitleRootView()
    }

    /// 顶栏标题短按：与单聊一致打开 Bot 详情
    @objc private func handleTitleTap() {
        openDetail()
    }

    /// 顶栏标题长按：仅私聊话题弹出话题列表，并给出轻触感反馈
    @objc private func handleTitleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began, mirror.allowsThreadSwitching(threadId: conversationId) else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        presentThreadSwitcher()
    }

    /// 让标题手势可与其他手势并行识别，避免触摸被其中一方吞掉
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    private func setupTranscript() {
        // 仅可清空上下文的默认话题启用上拉清空（空话题、忙态与非默认话题不启用）
        refreshPullToClearContext()
        transcriptController.onQuoteFocused = { [weak self] in
            self?.focusBridge.requestFocus()
        }
        transcriptController.onOpenArtifact = { [weak self] reference in
            self?.presentArtifact(reference)
        }
        addChild(transcriptController)
        transcriptController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transcriptController.view)
        NSLayoutConstraint.activate([
            transcriptController.view.topAnchor.constraint(equalTo: view.topAnchor),
            transcriptController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            transcriptController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            transcriptController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        transcriptController.didMove(toParent: self)
    }

    private func setupBottomDock() {
        dockHost = UIHostingController(rootView: makeDockRootView())
        // 由 SwiftUI 侧 onGeometryChange 在确定容器宽度后回报真实多行高度，避免 intrinsicContentSize 以无宽限制测成单行裁切
        dockHost.sizingOptions = []
        dockHost.safeAreaRegions = []
        dockHost.view.backgroundColor = .clear
        dockHost.view.translatesAutoresizingMaskIntoConstraints = false

        addChild(dockHost)
        view.addSubview(dockHost.view)
        dockHeightConstraint = dockHost.view.heightAnchor.constraint(
            equalToConstant: ceil(DS.Control.capsuleHeight + DS.Spacing.md)
        )
        NSLayoutConstraint.activate([
            dockHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            dockHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            dockHeightConstraint,
            // 直接锚定 UIKit keyboardLayoutGuide：弹出、收起与交互下拉全程与键盘帧同步
            dockHost.view.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])
        dockHost.didMove(toParent: self)

        // iOS 26 原生底部柔边虚化交互：让 collectionView 底部柔边围绕悬浮玻璃输入栏自然过渡
        let edgeInteraction = UIScrollEdgeElementContainerInteraction()
        edgeInteraction.scrollView = transcriptController.collectionView
        edgeInteraction.edge = .bottom
        dockHost.view.addInteraction(edgeInteraction)
    }

    private func updateDockHeight(_ height: CGFloat) {
        let target = max(ceil(DS.Control.capsuleHeight + DS.Spacing.md), ceil(height))
        guard dockHeightConstraint != nil, abs(dockHeightConstraint.constant - target) > 0.5 else { return }
        dockHeightConstraint.constant = target
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    private func setupJumpButton() {
        jumpButtonHost = UIHostingController(rootView: makeJumpButtonRootView())
        jumpButtonHost.sizingOptions = [.intrinsicContentSize]
        jumpButtonHost.safeAreaRegions = []
        jumpButtonHost.view.backgroundColor = .clear
        jumpButtonHost.view.translatesAutoresizingMaskIntoConstraints = false
        jumpButtonHost.view.isUserInteractionEnabled = transcriptController.scrollAwayState.isAway

        addChild(jumpButtonHost)
        view.addSubview(jumpButtonHost.view)
        NSLayoutConstraint.activate([
            jumpButtonHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            jumpButtonHost.view.bottomAnchor.constraint(equalTo: dockHost.view.topAnchor),
        ])
        jumpButtonHost.didMove(toParent: self)
        setupVoiceHUD()
    }

    private func setupVoiceHUD() {
        let voice = voice
        voiceHUDHost = UIHostingController(rootView: AnyView(
            ChatVoiceHUDHostView(voice: voice).dynamicTypeSize(dynamicTypeSize)
        ))
        // 固定整行高度（不按内容缩放）：浮层消失动画才能在原位播完，不会闪到别处
        voiceHUDHost.sizingOptions = []
        voiceHUDHost.safeAreaRegions = []
        voiceHUDHost.view.backgroundColor = .clear
        voiceHUDHost.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(voiceHUDHost)
        view.addSubview(voiceHUDHost.view)
        NSLayoutConstraint.activate([
            voiceHUDHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            voiceHUDHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            voiceHUDHost.view.heightAnchor.constraint(equalToConstant: DS.Control.capsuleHeight + DS.Spacing.md),
            voiceHUDHost.view.bottomAnchor.constraint(equalTo: dockHost.view.topAnchor),
        ])
        voiceHUDHost.didMove(toParent: self)

        voiceHoldOverlayHost = UIHostingController(rootView: AnyView(
            ChatVoiceHoldOverlayView(voice: voice).dynamicTypeSize(dynamicTypeSize)
        ))
        voiceHoldOverlayHost.sizingOptions = []
        voiceHoldOverlayHost.safeAreaRegions = []
        voiceHoldOverlayHost.view.backgroundColor = .clear
        voiceHoldOverlayHost.view.isUserInteractionEnabled = false
        voiceHoldOverlayHost.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(voiceHoldOverlayHost)
        view.addSubview(voiceHoldOverlayHost.view)
        NSLayoutConstraint.activate([
            voiceHoldOverlayHost.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            voiceHoldOverlayHost.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            voiceHoldOverlayHost.view.topAnchor.constraint(equalTo: view.topAnchor),
            voiceHoldOverlayHost.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        voiceHoldOverlayHost.didMove(toParent: self)
        observeVoiceRecording()
    }

    /// 按页面宽度更新顶栏标题可用宽度，只在宽度变化时重建标题宿主（避免布局回调内反复重建）
    private func syncTitleMaxWidth() {
        guard titleHost != nil, view.bounds.width > 0 else { return }
        let next = max(0, view.bounds.width - DS.Control.sessionHeaderNavSideClearance * 2)
        guard abs(next - titleMaxWidth) > 0.5 else { return }
        titleMaxWidth = next
        titleHost.rootView = makeTitleRootView()
    }

    private func makeTitleRootView() -> AnyView {
        let pageWidth = view.bounds.width > 0 ? view.bounds.width : (navigationController?.view.bounds.width ?? 0)
        let fallbackWidth = max(0, pageWidth - DS.Control.sessionHeaderNavSideClearance * 2)
        let maxWidth = titleMaxWidth > 0 ? titleMaxWidth : fallbackWidth
        let onOpenThreads: (() -> Void)? = mirror.allowsThreadSwitching(threadId: conversationId) ? { [weak self] in
            DispatchQueue.main.async { self?.presentThreadSwitcher() }
        } : nil
        return AnyView(
            ChatHeaderTitleView(
                mirror: mirror,
                conversationId: conversationId,
                maxWidth: maxWidth,
                onOpenDetail: { [weak self] in self?.openDetail() },
                onOpenThreads: onOpenThreads
            )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, session.remoteFiles)
        )
    }

    private func makeDockRootView() -> AnyView {
        AnyView(
            ChatBottomDock(
                session: session,
                serverId: serverId,
                conversationId: conversationId,
                focusBridge: focusBridge,
                voice: voice,
                onPickPhotos: { [weak self] in self?.presentPhotoPicker() },
                onTakePhoto: { [weak self] in self?.presentCamera() },
                onPickFiles: { [weak self] in self?.presentFilePicker() },
                onHeightChange: { [weak self] height in self?.updateDockHeight(height) }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, session.remoteFiles)
        )
    }

    private func makeJumpButtonRootView() -> AnyView {
        AnyView(
            ChatJumpToBottomHostView(
                mirror: mirror,
                conversationId: conversationId,
                scrollAway: transcriptController.scrollAwayState
            ) { [weak self] in
                guard let self else { return }
                self.transcriptController.scrollToBottomFromUserButton()
                if self.mirror.unreadCount(for: self.conversationId) > 0 {
                    self.session.markRead(conversationId: self.conversationId)
                }
            }
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    // MARK: - 已读状态协同

    private var isConversationFocusedForRead: Bool {
        !isPrewarming && isVisibleOnScreen && isAppActive
    }

    private func setupAppLifecycleObservers() {
        let center = NotificationCenter.default
        let activeObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAppActive = true
                self?.syncReadState()
            }
        }
        let resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isAppActive = false
                self?.syncReadState()
            }
        }
        appLifecycleObservers = [activeObserver, resignObserver]
    }

    /// 点按录音浮层只在点按录音时接收触摸（✕ 取消），平时与长按录音时不挡住下层交互
    private func observeVoiceRecording() {
        withObservationTracking {
            voiceHUDHost.view.isUserInteractionEnabled = voice.isRecording && voice.isTapRecording
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeVoiceRecording() }
        }
    }

    private func startObservingReadState() {
        guard !isObservingReadState else { return }
        isObservingReadState = true
        observeReadStateChange()
    }

    private func observeReadStateChange() {
        guard isObservingReadState else { return }
        withObservationTracking {
            _ = transcriptController.scrollAwayState.isAway
            _ = mirror.unreadCount(for: conversationId)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingReadState else { return }
                self.syncReadState()
                self.observeReadStateChange()
            }
        }
    }

    private func syncReadState() {
        let focused = isConversationFocusedForRead
        let isAway = transcriptController.scrollAwayState.isAway
        let unreadCount = mirror.unreadCount(for: conversationId)
        if jumpButtonHost != nil, jumpButtonHost.view.isUserInteractionEnabled != isAway {
            jumpButtonHost.view.isUserInteractionEnabled = isAway
        }

        if focused && !isAway && unreadCount > 0 {
            session.markRead(conversationId: conversationId)
        }
    }

    // MARK: - 会话存在性与菜单同步

    private func startObservingTarget() {
        guard !isObservingTarget else { return }
        isObservingTarget = true
        observeTargetChange()
    }

    private func observeTargetChange() {
        guard isObservingTarget else { return }
        syncTitleLongPressAvailability()
        withObservationTracking {
            _ = mirror.bots
            _ = mirror.threads
            _ = mirror.projects
            _ = mirror.closedThreadsByProject
            _ = mirror.draftThreads
            _ = mirror.threadStatuses
            _ = mirror.subagentsByThread
            _ = mirror.tasks(for: conversationId)
            _ = mirror.isRexInstalled
            _ = session.remoteConnected
            _ = session.remoteRejection
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingTarget else { return }
                self.syncTargetAvailability()
                self.refreshPullToClearContext()
                self.refreshTrailingMenu()
                self.observeTargetChange()
            }
        }
    }

    private func syncTargetAvailability() {
        let target = mirror.target(for: conversationId)
        let exists = target != nil
        let project = target.flatMap { mirror.project(for: $0.thread) }
        let readOnlyProjectStatus: ProjectStatus? = if let project, project.status != .active {
            project.status
        } else {
            nil
        }
        let readOnly = readOnlyProjectStatus != nil
        guard exists != lastTargetExisted || readOnlyProjectStatus != lastReadOnlyProjectStatus else { return }
        lastTargetExisted = exists
        lastReadOnlyProjectStatus = readOnlyProjectStatus
        transcriptController.view.isHidden = !exists
        dockHost.view.isHidden = !exists || readOnly
        // 只读页仍保留「回到底部」用于查看历史
        jumpButtonHost.view.isHidden = !exists
        if readOnly { voice.cancel() }
        mentionOverlayController.updateLayout()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        if exists {
            contentUnavailableConfiguration = nil
            syncReadOnlyNotice(project)
        } else {
            syncReadOnlyNotice(nil)
            var config = UIContentUnavailableConfiguration.empty()
            config.text = L("会话不存在", "Session Not Found")
            config.image = UIImage(systemName: "person.crop.circle.badge.xmark")
            contentUnavailableConfiguration = config
        }
    }

    /// 同步只读项目（归档中 / 已归档）的顶部只读提示胶囊
    private func syncReadOnlyNotice(_ projectOverride: Project? = nil) {
        let project = projectOverride ?? mirror.target(for: conversationId).flatMap { mirror.project(for: $0.thread) }
        guard let project, project.status != .active else {
            readOnlyNoticeHost?.willMove(toParent: nil)
            readOnlyNoticeHost?.view.removeFromSuperview()
            readOnlyNoticeHost?.removeFromParent()
            readOnlyNoticeHost = nil
            return
        }
        let root = AnyView(ProjectReadOnlyNotice(project: project).dynamicTypeSize(dynamicTypeSize))
        if let host = readOnlyNoticeHost {
            host.rootView = root
            return
        }
        let host = UIHostingController(rootView: root)
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: DS.Spacing.md),
        ])
        host.didMove(toParent: self)
        readOnlyNoticeHost = host
    }

    private func refreshPullToClearContext() {
        // 仅默认话题且存在可清空上下文时启用上拉清空
        guard mirror.canClearContext(forThread: conversationId) else {
            transcriptController.onPullToClearContext = nil
            return
        }
        guard transcriptController.onPullToClearContext == nil else { return }
        transcriptController.onPullToClearContext = { [weak self] in
            self?.clearContext()
        }
    }

    /// 清空当前默认话题上下文（与顶栏「更多 › 清空上下文」一致）
    private func clearContext() {
        guard mirror.canClearContext(forThread: conversationId),
              let target = mirror.target(for: conversationId) else { return }
        session.perform(.resetBotContext(target.bot))
    }

    /// 弹出共享话题切换列表：选择、新建、重命名与关闭话题（仅私聊话题提供）
    private func presentThreadSwitcher() {
        guard mirror.allowsThreadSwitching(threadId: conversationId) else { return }
        guard let bot = mirror.target(for: conversationId)?.bot else { return }
        let root = ThreadSwitcherSheet(
            mirror: mirror,
            bot: bot,
            currentThreadId: conversationId,
            onSelect: { [weak self] thread in
                self?.selectThreadFromSheet(thread.id)
            },
            onNewThread: { [weak self] in
                self?.createThreadFromSheet()
            },
            onRename: { [weak self] thread, title in
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return }
                self?.session.perform(.renameThread(threadId: thread.id, title: trimmed))
            },
            onClose: { [weak self] thread in
                self?.closeThreadFromSheet(thread)
            }
        )
        .dynamicTypeSize(dynamicTypeSize)
        .environment(\.remoteFiles, session.remoteFiles)
        let host = UIHostingController(rootView: AnyView(root))
        host.modalPresentationStyle = .pageSheet
        presentSheet(host)
    }

    /// 弹出页统一挂在导航控制器上：就地替换栈顶聊天页时不影响正在收起的 Sheet
    private func presentSheet(_ host: UIViewController) {
        (navigationController ?? self).present(host, animated: true)
    }

    /// 收起挂在导航控制器上的 Sheet
    private func dismissSheet() {
        (navigationController ?? self).dismiss(animated: true)
    }

    /// 先就地换好底层聊天页，再收起 Sheet；Sheet 滑落后直接露出新话题，不出现横向推入跳变
    private func selectThreadFromSheet(_ threadId: String) {
        let presenter = navigationController ?? self
        onSelectThread(threadId)
        presenter.dismiss(animated: true)
    }

    private func createThreadFromSheet() {
        guard let bot = mirror.target(for: conversationId)?.bot else { return }
        Task { [weak self] in
            guard let self, let threadId = await self.session.startNewThread(botId: bot.id, fromThreadId: self.conversationId) else { return }
            if threadId == self.conversationId {
                self.dismissSheet()
            } else {
                self.selectThreadFromSheet(threadId)
            }
        }
    }

    private func closeThreadFromSheet(_ thread: BotThread) {
        Task { [weak self] in
            guard let self else { return }
            let closed = await self.session.closeThread(threadId: thread.id)
            guard closed != nil, thread.id == self.conversationId else { return }
            self.selectThreadFromSheet(thread.botId)
        }
    }

    private func refreshTrailingMenu() {
        guard let target = mirror.target(for: conversationId) else {
            navigationItem.rightBarButtonItem = nil
            navigationItem.rightBarButtonItems = nil
            lastMenuState = nil
            return
        }
        let thread = target.thread
        let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
        let status = ServerConnectionStatus(session: session)
        let isDefaultThread = thread.isDefault
        let canRename = mirror.canRenameThread(thread)
        let canComplete: Bool = {
            guard let projectId = thread.projectId,
                  mirror.project(id: projectId)?.status == .active else { return false }
            return !thread.isDefault && !thread.isDraft && thread.status == .open
        }()
        if let last = lastMenuState,
           last.showsRex == showsRex,
           last.status == status,
           last.isDefaultThread == isDefaultThread,
           last.canRename == canRename,
           last.canComplete == canComplete {
            return
        }
        lastMenuState = (showsRex, status, isDefaultThread, canRename, canComplete)
        var coreSection: [MenuElement] = []
        if isDefaultThread {
            coreSection.append(.action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble")
            ) { [weak self] in
                self?.session.perform(.resetBotContext(target.bot))
            })
        } else if canRename {
            coreSection.append(.action(
                title: L("重命名", "Rename"),
                icon: .systemImage("pencil")
            ) { [weak self] in
                self?.presentRenameAlert(for: thread)
            })
        }
        var openSection: [MenuElement] = []
        if showsRex {
            openSection.append(.action(title: SessionTerminalEntry.rex.openTitle, icon: .systemImage(SessionTerminalEntry.symbolName)) { [weak self] in
                guard let self else { return }
                self.session.openInRex(target.bot, threadId: self.conversationId)
            })
        }
        var finishSection: [MenuElement] = []
        if canComplete {
            finishSection.append(.action(
                title: L("完成", "Complete"),
                icon: .systemImage("checkmark.circle")
            ) { [weak self] in
                self?.completeProjectThread(thread)
            })
        }
        let menuModel = MenuModel.sectioned(
            title: status == .connected ? "" : status.title,
            [coreSection, openSection, finishSection]
        )
        if status == .connected, menuModel.isEmpty {
            navigationItem.rightBarButtonItem = nil
            navigationItem.rightBarButtonItems = nil
            return
        }
        // 更多按钮兼作连接状态指示：连接中图标呼吸闪动，异常时换成空心感叹号
        let item = UIBarButtonItem(
            image: UIImage(systemName: status.isFailing ? ServerConnectionStatus.warningSymbol : "ellipsis"),
            // 连接中或异常时用菜单标题给出状态说明；无可用动作时仍保留状态按钮但不弹空菜单
            menu: menuModel.isEmpty
                ? nil
                : NativeMenuBuilder.uiMenu(menuModel)
        )
        if status == .connecting {
            item.addSymbolEffect(.pulse)
        }
        item.accessibilityLabel = status == .connected ? L("更多", "More") : "\(L("更多", "More"))，\(status.title)"
        navigationItem.rightBarButtonItem = nil
        navigationItem.rightBarButtonItems = nil
        navigationItem.rightBarButtonItem = item
    }

    /// 聊天顶栏「重命名」原生输入弹窗
    private func presentRenameAlert(for thread: BotThread) {
        let alert = UIAlertController(
            title: L("重命名会话", "Rename Session"),
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.text = thread.title
            field.placeholder = L("会话名称", "Session Name")
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: L("取消", "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("确定", "OK"), style: .default) { [weak self, weak alert] _ in
            let trimmed = (alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != thread.title else { return }
            self?.session.perform(.renameThread(threadId: thread.id, title: trimmed))
        })
        (navigationController ?? self).present(alert, animated: true)
    }

    /// 聊天顶栏「完成」项目会话：关闭会话后退回项目主页
    private func completeProjectThread(_ thread: BotThread) {
        Task { [weak self] in
            guard let self else { return }
            guard await self.session.closeThread(threadId: thread.id) != nil else { return }
            if self.navigationController?.topViewController === self {
                self.navigationController?.popViewController(animated: true)
            }
        }
    }

    // MARK: - 附件选择与网页预览

    /// 本机暂存待上传附件的目录
    private nonisolated static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("LuluBotUploads", isDirectory: true)
    }

    private func stagingURL(named name: String) -> URL {
        let directory = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(name)
    }

    private func presentPhotoPicker() {
        mentionOverlayController.dismissForModalPresentation()
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentFilePicker() {
        mentionOverlayController.dismissForModalPresentation()
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentCamera() {
        mentionOverlayController.dismissForModalPresentation()
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            session.toast = L("当前设备不可用相机", "Camera is not available on this device")
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            presentCameraPicker()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if granted {
                        self.presentCameraPicker()
                    } else {
                        self.presentCameraPermissionAlert()
                    }
                }
            }
        case .denied, .restricted:
            presentCameraPermissionAlert()
        @unknown default:
            presentCameraPermissionAlert()
        }
    }

    private func presentCameraPicker() {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.cameraCaptureMode = .photo
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentCameraPermissionAlert() {
        let alert = UIAlertController(
            title: L("无法使用相机", "Camera Access Needed"),
            message: L("请在系统设置中允许 \(L10n.appName) 访问相机", "Allow \(L10n.appName) to access the camera in Settings"),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: L("取消", "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: L("去设置", "Open Settings"), style: .default) { _ in
            Task { @MainActor in
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
        })
        present(alert, animated: true)
    }

    nonisolated func imagePickerController(
        _ picker: UIImagePickerController,
        didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
    ) {
        let image = info[.originalImage] as? UIImage
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
        }
        guard let image else { return }
        Task { @MainActor [weak self] in
            self?.stageCameraPhoto(image)
        }
    }

    nonisolated func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        MainActor.assumeIsolated {
            picker.dismiss(animated: true)
        }
    }

    /// 相机拍好的图片按与相册选图一致的管线暂存并加入草稿附件
    private func stageCameraPhoto(_ image: UIImage) {
        let conversationId = self.conversationId
        let fileName = CameraPhoto.fileName(at: Date())
        let jpegQuality = CameraPhotoEncoding.jpegCompressionQuality
        Task.detached(priority: .userInitiated) {
            let normalized = Self.uprightImage(image)
            guard let rawData = normalized.jpegData(compressionQuality: jpegQuality) else { return }
            let optimized = ImageUploadOptimizer.optimize(
                data: rawData,
                originalExtension: CameraPhoto.fileExtension,
                policy: .photoPickerPolicy
            )
            let dataToWrite = optimized?.data ?? rawData
            let directory = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent(fileName)
            guard (try? dataToWrite.write(to: destination, options: .atomic)) != nil else { return }
            let attachment = AttachmentItem(
                kind: .image,
                displayName: destination.lastPathComponent,
                pathOrURL: destination.path,
                isTemporary: true
            )
            await MainActor.run { [weak self] in
                self?.drafts.addAttachment(attachment, for: conversationId)
            }
        }
    }

    /// 将相机返回的图片按方向重绘为正方向，确保编码成 JPEG 后不会旋转
    private nonisolated static func uprightImage(_ image: UIImage) -> UIImage {
        guard image.imageOrientation != .up else { return image }
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    private func presentArtifact(_ artifact: ArtifactReference) {
        mentionOverlayController.dismissForModalPresentation()
        ArtifactPreviewPresenter.present(
            reference: artifact,
            meta: mirror.artifact(id: artifact.id),
            serverId: serverId,
            session: session,
            from: self,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        let conversationId = MainActor.assumeIsolated {
            picker.dismiss(animated: true)
            return self.conversationId
        }
        for result in results {
            Self.importPhotoProvider(result.itemProvider, conversationId: conversationId) { [weak self] attachment in
                self?.drafts.addAttachment(attachment, for: conversationId)
            }
        }
    }

    private nonisolated static func importPhotoProvider(
        _ provider: NSItemProvider,
        conversationId: String,
        onReady: @escaping @MainActor @Sendable (AttachmentItem) -> Void
    ) {
        let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        let typeIdentifier = isVideo ? UTType.movie.identifier : UTType.image.identifier
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
            guard let url else { return }
            let directory = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination: URL
            if !isVideo, let optimized = ImageUploadOptimizer.optimize(fileAt: url, policy: .photoPickerPolicy) {
                destination = directory.appendingPathComponent("photo.\(optimized.fileExtension)")
                guard (try? optimized.data.write(to: destination)) != nil else { return }
            } else {
                let ext = url.pathExtension.isEmpty ? (isVideo ? "mov" : "jpg") : url.pathExtension
                destination = directory.appendingPathComponent("\(isVideo ? "video" : "photo").\(ext)")
                guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else { return }
            }
            let attachment = AttachmentItem(
                kind: isVideo ? .video : .image,
                displayName: destination.lastPathComponent,
                pathOrURL: destination.path,
                isTemporary: true
            )
            Task { @MainActor in
                onReady(attachment)
            }
        }
    }

    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            for source in urls {
                let scoped = source.startAccessingSecurityScopedResource()
                defer { if scoped { source.stopAccessingSecurityScopedResource() } }
                let destination = self.stagingURL(named: source.lastPathComponent)
                guard (try? FileManager.default.copyItem(at: source, to: destination)) != nil else { continue }
                self.drafts.addAttachment(
                    AttachmentItem(
                        kind: MediaFileClassifier.kind(forPath: destination.path),
                        displayName: source.lastPathComponent,
                        pathOrURL: destination.path,
                        isTemporary: true
                    ),
                    for: self.conversationId
                )
            }
        }
    }

    isolated deinit {
        mentionOverlayController.teardown()
        isObservingTarget = false
        isObservingReadState = false
        for observer in appLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
