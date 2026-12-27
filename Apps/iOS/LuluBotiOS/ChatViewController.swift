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
/// - 顶栏：原生 `navigationItem.titleView` 胶囊 + `rightBarButtonItem` 菜单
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

    /// 调试构建：环境变量 LULUBOT_DEBUG_PROJECT_SHEET 指定项目会话打开后直接弹出的 Sheet（截图验收用）
    private static var debugProjectSheet: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_PROJECT_SHEET"]
        #else
        nil
        #endif
    }

    /// 调试构建：环境变量 LULUBOT_DEBUG_SHOW_TOPICS 为 1 时打开普通单聊后自动拉起话题切换 Sheet（截图验收用）
    private static var debugShowsTopics: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_SHOW_TOPICS"] == "1"
        #else
        false
        #endif
    }

    let session: EngineSession
    let models: ConversationModels
    let serverId: String
    let conversationId: String
    private let onOpenDetail: () -> Void
    private let onOpenGeneratedContent: () -> Void
    /// 推入项目信息页（由导航宿主统一压栈，与 Bot 详情页一致）
    private let onOpenProjectInfo: (String) -> Void
    /// 切到指定话题（由导航宿主推入新话题的聊天页）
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
    /// 调试构建：是否已触发过自动弹出项目 Sheet
    private var hasTriggeredDebugProjectSheet = false
    /// 调试构建：是否已触发过自动打开话题切换 Sheet
    private var hasTriggeredDebugTopics = false
    private var lastTargetExisted = true
    /// 上一次构建右上角菜单时的 Rex 入口显示状态、连接状态、默认话题标记与话题数（避免重复重建，同时响应变化）
    private var lastMenuState: (showsRex: Bool, status: ServerConnectionStatus, isDefaultThread: Bool, topicCount: Int)?
    /// 最后一次构建项目顶栏按钮时的项目、受阻与进行中卡片数、归档状态及连接状态
    private var lastProjectBarState: (projectId: String, blockedCount: Int, doingCount: Int, isArchived: Bool, status: ServerConnectionStatus)?
    /// 上一次标题栏所属项目与只读态（变化时重建 titleView）
    private var lastTitleProjectId: String?
    /// 已归档项目只读提示浮层宿主（仅只读项目存在）
    private var readOnlyNoticeHost: UIHostingController<AnyView>?
    /// 当前聊天页是否因已归档项目而只读（隐藏输入框）
    private var lastReadOnlyProject = false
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
        onOpenGeneratedContent: @escaping () -> Void,
        onOpenProjectInfo: @escaping (String) -> Void,
        onSelectThread: @escaping (String) -> Void
    ) {
        self.session = session
        self.models = models
        self.serverId = serverId
        self.conversationId = conversationId
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenDetail = onOpenDetail
        self.onOpenGeneratedContent = onOpenGeneratedContent
        self.onOpenProjectInfo = onOpenProjectInfo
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
        view.backgroundColor = .systemBackground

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
            triggerDebugProjectSheetIfNeeded()
            triggerDebugTopicsIfNeeded()
        }
        if Self.debugShowsDetail, !hasTriggeredDebugDetail {
            hasTriggeredDebugDetail = true
            onOpenDetail()
        }
    }

    /// 调试构建：按环境变量自动弹出项目信息 / 进展 / 成员与话题 Sheet（截图验收用）
    private func triggerDebugProjectSheetIfNeeded() {
        guard !hasTriggeredDebugProjectSheet, let sheet = Self.debugProjectSheet,
              let target = mirror.target(for: conversationId),
              let project = mirror.project(for: target.thread) else { return }
        hasTriggeredDebugProjectSheet = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let liveProject = self.mirror.project(id: project.id) ?? project
            switch sheet {
            case "info":
                self.onOpenProjectInfo(liveProject.id)
            case "progress":
                self.presentProjectProgressSheet(liveProject)
            case "members":
                self.presentProjectMembersSheet(target: target, project: liveProject)
            default:
                break
            }
        }
    }

    /// 调试构建：按环境变量自动打开普通单聊的话题切换 Sheet（截图验收用）
    private func triggerDebugTopicsIfNeeded() {
        guard !hasTriggeredDebugTopics, Self.debugShowsTopics,
              mirror.target(for: conversationId) != nil,
              let thread = mirror.thread(id: conversationId),
              mirror.project(for: thread) == nil else { return }
        hasTriggeredDebugTopics = true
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
        // 胶囊不再套 SwiftUI Button，用 UIKit 手势识别短按 / 长按，避免与交互式玻璃内部手势打架
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleTitleLongPress(_:)))
        longPress.minimumPressDuration = SessionHeaderCapsuleMetrics.longPressDuration
        longPress.delegate = self
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTitleTap))
        tap.require(toFail: longPress)
        tap.delegate = self
        titleHost.view.addGestureRecognizer(longPress)
        titleHost.view.addGestureRecognizer(tap)
        refreshTrailingMenu()
    }

    /// 顶栏胶囊短按：单聊打开 Bot 详情，项目聊打开项目信息页
    @objc private func handleTitleTap() {
        guard let target = mirror.target(for: conversationId) else { return }
        if let project = mirror.project(for: target.thread) {
            let liveProject = mirror.project(id: project.id) ?? project
            onOpenProjectInfo(liveProject.id)
        } else {
            onOpenDetail()
        }
    }

    /// 顶栏胶囊长按：单聊弹出话题列表，项目聊弹出成员与话题，并给出轻触感反馈
    @objc private func handleTitleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        guard recognizer.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        guard let target = mirror.target(for: conversationId) else { return }
        if let project = mirror.project(for: target.thread) {
            presentProjectMembersSheet(target: target, project: mirror.project(id: project.id) ?? project)
        } else {
            presentThreadSwitcher()
        }
    }

    /// 让胶囊手势可与交互式玻璃内部手势并行识别，避免触摸被其中一方吞掉
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    private func setupTranscript() {
        // 当前已是没有消息的非默认话题时不上拉重复新建（与 EngineSession.startNewTopic 防抖一致）
        refreshPullToNewTopic()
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

    private func makeTitleRootView() -> AnyView {
        if let target = mirror.target(for: conversationId),
           let project = mirror.project(for: target.thread) {
            return AnyView(
                ProjectHeaderCapsuleView(
                    mirror: mirror,
                    project: project,
                    target: target,
                    onOpenInfo: { [weak self] in
                        guard let self else { return }
                        let liveProject = self.mirror.project(id: project.id) ?? project
                        self.onOpenProjectInfo(liveProject.id)
                    },
                    onOpenMembers: { [weak self] in
                        guard let self else { return }
                        let liveTarget = self.mirror.target(for: self.conversationId) ?? target
                        let liveProject = self.mirror.project(id: project.id) ?? project
                        self.presentProjectMembersSheet(target: liveTarget, project: liveProject)
                    }
                )
                .dynamicTypeSize(dynamicTypeSize)
                .environment(\.remoteFiles, session.remoteFiles)
            )
        }
        return AnyView(
            ChatHeaderCapsuleView(
                mirror: mirror,
                conversationId: conversationId,
                onOpenDetail: { [weak self] in self?.onOpenDetail() },
                onOpenTopics: { [weak self] in
                    DispatchQueue.main.async { self?.presentThreadSwitcher() }
                }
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
        withObservationTracking {
            _ = mirror.bots
            _ = mirror.threads
            _ = mirror.projects
            _ = mirror.projectBoards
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
                self.refreshTitleIfNeeded()
                self.refreshPullToNewTopic()
                self.refreshTrailingMenu()
                self.observeTargetChange()
            }
        }
    }

    private func syncTargetAvailability() {
        let exists = mirror.target(for: conversationId) != nil
        let readOnly = mirror.isReadOnlyProjectThread(conversationId)
        guard exists != lastTargetExisted || readOnly != lastReadOnlyProject else { return }
        lastTargetExisted = exists
        lastReadOnlyProject = readOnly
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
            syncReadOnlyNotice()
        } else {
            syncReadOnlyNotice(nil)
            var config = UIContentUnavailableConfiguration.empty()
            config.text = L("会话已删除", "Conversation Deleted")
            config.image = UIImage(systemName: "person.crop.circle.badge.xmark")
            contentUnavailableConfiguration = config
        }
    }

    /// 标题栏所属项目变化时重建 titleView（非项目 ↔ 项目切换）
    private func refreshTitleIfNeeded() {
        guard titleHost != nil else { return }
        let projectId = mirror.target(for: conversationId).flatMap { mirror.project(for: $0.thread)?.id }
        guard projectId != lastTitleProjectId else { return }
        lastTitleProjectId = projectId
        titleHost.rootView = makeTitleRootView()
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

    private func refreshPullToNewTopic() {
        guard mirror.target(for: conversationId) != nil,
              mirror.shouldStartNewTopic(from: conversationId) else {
            transcriptController.onPullToNewTopic = nil
            return
        }
        guard transcriptController.onPullToNewTopic == nil else { return }
        transcriptController.onPullToNewTopic = { [weak self] in
            self?.startNewTopic()
        }
    }

    /// 在当前 Bot 下新建话题并切换过去（防抖由 EngineSession 统一处理）
    private func startNewTopic() {
        guard let bot = mirror.target(for: conversationId)?.bot else { return }
        let projectId = mirror.thread(id: conversationId)?.projectId
        Task { [weak self] in
            guard let self, let threadId = await self.session.startNewTopic(
                botId: bot.id,
                fromThreadId: self.conversationId,
                projectId: projectId
            ) else { return }
            if threadId != self.conversationId {
                self.onSelectThread(threadId)
            }
        }
    }

    /// 弹出共享话题切换列表：选择、新建、重命名与关闭话题
    private func presentThreadSwitcher() {
        guard let bot = mirror.target(for: conversationId)?.bot else { return }
        let root = ThreadSwitcherSheet(
            mirror: mirror,
            bot: bot,
            currentThreadId: conversationId,
            onSelect: { [weak self] thread in
                self?.selectThreadFromSheet(thread.id)
            },
            onNewTopic: { [weak self] in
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
            guard let self, let threadId = await self.session.startNewTopic(botId: bot.id, fromThreadId: self.conversationId) else { return }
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
            lastProjectBarState = nil
            return
        }
        if let project = mirror.project(for: target.thread) {
            refreshProjectBarItems(target: target, project: project)
            lastMenuState = nil
            return
        }
        if lastProjectBarState != nil {
            lastProjectBarState = nil
            navigationItem.rightBarButtonItems = nil
        }
        let showsRex = mirror.sessionTerminalEntry(platform: .iOS) == .rex
        let status = ServerConnectionStatus(session: session)
        let isDefaultThread = mirror.thread(id: conversationId)?.isDefault ?? false
        let topicCount = mirror.switchItems(for: target.bot).count
        if navigationItem.rightBarButtonItem != nil,
           let last = lastMenuState,
           last.showsRex == showsRex,
           last.status == status,
           last.isDefaultThread == isDefaultThread,
           last.topicCount == topicCount {
            return
        }
        lastMenuState = (showsRex, status, isDefaultThread, topicCount)
        var elements: [MenuElement] = [
            .action(
                title: L("话题列表", "Topics"),
                subtitle: topicCount > 1 ? L("\(topicCount) 个话题", "\(topicCount) topics") : nil,
                icon: .systemImage(Self.topicSymbolName)
            ) { [weak self] in
                DispatchQueue.main.async { self?.presentThreadSwitcher() }
            },
            .action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble")
            ) { [weak self] in
                self?.startNewTopic()
            },
            .action(
                title: L("查看生成内容", "View Generated Content"),
                icon: .systemImage("square.grid.2x2")
            ) { [weak self] in
                self?.onOpenGeneratedContent()
            },
        ]
        if showsRex {
            elements.append(.action(title: L("用 Rex 打开", "Open in Rex"), icon: .systemImage(SessionTerminalEntry.symbolName)) { [weak self] in
                self?.session.openInRex(target.bot)
            })
        }
        if isDefaultThread {
            elements.append(.action(
                title: L("清空上下文", "Clear Context"),
                icon: .systemImage("arrow.counterclockwise")
            ) { [weak self] in
                self?.session.perform(.resetBotContext(target.bot))
            })
        }
        // 更多按钮兼作连接状态指示：连接中图标呼吸闪动，异常时换成空心感叹号
        let item = UIBarButtonItem(
            image: UIImage(systemName: status.isFailing ? ServerConnectionStatus.warningSymbol : "ellipsis"),
            // 连接中或异常时用菜单标题给出状态说明
            menu: NativeMenuBuilder.uiMenu(MenuModel(title: status == .connected ? "" : status.title, elements: elements))
        )
        if status == .connecting {
            item.addSymbolEffect(.pulse)
        }
        item.accessibilityLabel = status == .connected ? L("更多", "More") : "\(L("更多", "More"))，\(status.title)"
        navigationItem.rightBarButtonItems = nil
        navigationItem.rightBarButtonItem = item
    }

    /// 顶栏「话题列表 / 成员与话题」菜单项图标
    private static let topicSymbolName = "text.bubble"

    // MARK: - 项目顶栏与底部 sheet

    private static let progressSymbolName = "chart.bar.doc.horizontal"

    /// 项目话题顶栏右侧仅保留单个「更多」按钮（有受阻卡片时带微橙点）
    private func refreshProjectBarItems(target: ChatTarget, project: Project) {
        let counts = mirror.projectProgressCounts(projectId: project.id)
        let isArchived = project.status != .active
        let status = ServerConnectionStatus(session: session)
        if let last = lastProjectBarState,
           last.projectId == project.id,
           last.blockedCount == counts.blocked,
           last.doingCount == counts.doing,
           last.isArchived == isArchived,
           last.status == status {
            return
        }
        lastProjectBarState = (project.id, counts.blocked, counts.doing, isArchived, status)
        let symbolName = status.isFailing ? ServerConnectionStatus.warningSymbol : "ellipsis"
        let more = UIBarButtonItem(
            image: Self.projectMoreImage(symbolName: symbolName, hasBlocked: counts.blocked > 0),
            menu: deferredProjectMoreMenu(status: status)
        )
        if status == .connecting {
            more.addSymbolEffect(.pulse)
        }
        let baseLabel = counts.blocked > 0
            ? L("更多，\(counts.blocked) 项受阻", "More, \(counts.blocked) blocked")
            : L("更多", "More")
        more.accessibilityLabel = status == .connected ? baseLabel : "\(baseLabel)，\(status.title)"
        navigationItem.rightBarButtonItems = nil
        navigationItem.rightBarButtonItem = more
    }

    /// 项目会话「更多」菜单每次展开时按最新镜像与连接状态现拼，避免 Rex 开关、进展计数与归档状态过期
    private func deferredProjectMoreMenu(status: ServerConnectionStatus) -> UIMenu {
        UIMenu(title: status == .connected ? "" : status.title, children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                let build: @MainActor () -> [UIMenuElement] = {
                    guard let self,
                          let target = self.mirror.target(for: self.conversationId),
                          let project = self.mirror.project(for: target.thread) else { return [] }
                    return NativeMenuBuilder.uiMenu(self.projectMoreMenuModel(target: target, project: project)).children
                }
                if Foundation.Thread.isMainThread {
                    MainActor.assumeIsolated { completion(build()) }
                } else {
                    DispatchQueue.main.async { MainActor.assumeIsolated { completion(build()) } }
                }
            }
        ])
    }

    /// 项目会话「更多」菜单：成员与话题、开启新话题、项目进展（含数量摘要）、查看生成内容、用 Rex 打开
    private func projectMoreMenuModel(target: ChatTarget, project: Project) -> MenuModel {
        let counts = mirror.projectProgressCounts(projectId: project.id)
        let liveProject = mirror.project(id: project.id) ?? project
        let status = ServerConnectionStatus(session: session)
        var elements: [MenuElement] = [
            .action(
                title: L("成员与话题", "Members & Topics"),
                icon: .systemImage(Self.topicSymbolName)
            ) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let current = self.mirror.project(id: liveProject.id) ?? liveProject
                    let liveTarget = self.mirror.target(for: self.conversationId) ?? target
                    self.presentProjectMembersSheet(target: liveTarget, project: current)
                }
            },
            .action(
                title: L("开启新话题", "New Topic"),
                icon: .systemImage("plus.bubble")
            ) { [weak self] in
                self?.startNewTopic()
            },
            .action(
                title: ProjectProgressMenuText.title,
                subtitle: ProjectProgressMenuText.subtitle(for: counts),
                icon: .systemImage(Self.progressSymbolName)
            ) { [weak self] in
                DispatchQueue.main.async {
                    guard let self else { return }
                    let current = self.mirror.project(id: liveProject.id) ?? liveProject
                    self.presentProjectProgressSheet(current)
                }
            },
            .action(
                title: L("查看生成内容", "View Generated Content"),
                icon: .systemImage("square.grid.2x2")
            ) { [weak self] in
                self?.onOpenGeneratedContent()
            },
        ]
        if mirror.sessionTerminalEntry(platform: .iOS) == .rex {
            elements.append(.action(
                title: L("用 Rex 打开", "Open in Rex"),
                icon: .systemImage(SessionTerminalEntry.symbolName)
            ) { [weak self] in
                self?.session.openInRex(target.bot)
            })
        }
        return MenuModel(title: status == .connected ? "" : status.title, elements: elements)
    }

    /// 项目会话「更多」图标：无受阻时直接返回系统模板图标，有受阻时注册深浅色双变体图片以自动跟随外观切换
    private static func projectMoreImage(symbolName: String, hasBlocked: Bool) -> UIImage? {
        guard hasBlocked else { return UIImage(systemName: symbolName) }
        let config = UIImage.SymbolConfiguration(pointSize: DS.FontSize.xl, weight: .medium)
        guard let base = UIImage(systemName: symbolName, withConfiguration: config) else { return nil }
        let dotSize = DS.Bubble.typingDotSize
        let size = CGSize(width: base.size.width + dotSize / 2, height: base.size.height + dotSize / 2)
        let asset = UIImageAsset()
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let labelColor = UIColor.label.resolvedColor(with: traits)
            let dotColor = UIColor.systemOrange.resolvedColor(with: traits)
            let tinted = base.withTintColor(labelColor, renderingMode: .alwaysOriginal)
            let rendered = UIGraphicsImageRenderer(size: size).image { _ in
                tinted.draw(in: CGRect(origin: .zero, size: base.size))
                let dotRect = CGRect(
                    x: base.size.width - dotSize / 2,
                    y: base.size.height / 2 - dotSize / 2,
                    width: dotSize,
                    height: dotSize
                )
                dotColor.setFill()
                UIBezierPath(ovalIn: dotRect).fill()
            }.withRenderingMode(.alwaysOriginal)
            asset.register(rendered, with: traits)
        }
        return asset.image(with: .current)
    }

    /// 全高 page sheet 通用配置（使用系统默认 .large()，不设半高 detent）
    private func presentProjectSheet(_ root: AnyView) {
        let host = UIHostingController(rootView: root)
        host.modalPresentationStyle = .pageSheet
        presentSheet(host)
    }

    /// 顶栏项目胶囊点击：底部 sheet「成员与话题」
    private func presentProjectMembersSheet(target: ChatTarget, project: Project) {
        presentProjectSheet(AnyView(
            ProjectMemberTopicsSheet(
                mirror: mirror,
                projectId: project.id,
                currentThreadId: conversationId,
                onSelectThread: { [weak self] threadId in
                    self?.selectThreadFromSheet(threadId)
                },
                onNewTopic: { [weak self] bot in
                    self?.createProjectTopicFromSheet(bot, in: project)
                },
                onRename: { [weak self] thread, title in
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    self?.session.perform(.renameThread(threadId: thread.id, title: trimmed))
                },
                onClose: { [weak self] thread in
                    Task { [weak self] in
                        guard let self, await self.session.closeThread(threadId: thread.id) != nil else { return }
                        if thread.id == self.conversationId {
                            self.selectThreadFromSheet(thread.botId)
                        }
                    }
                }
            )
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, session.remoteFiles)
        ))
    }

    /// 进展按钮：底部 sheet 紧凑单行进展清单，点卡片直切负责话题
    private func presentProjectProgressSheet(_ project: Project) {
        presentProjectSheet(AnyView(
            ProjectProgressSheet(mirror: mirror, projectId: project.id) { [weak self] threadId in
                self?.selectThreadFromSheet(threadId)
            }
            .dynamicTypeSize(dynamicTypeSize)
            .environment(\.remoteFiles, session.remoteFiles)
        ))
    }

    private func createProjectTopicFromSheet(_ bot: Bot, in project: Project) {
        Task { [weak self] in
            guard let self, let thread = await self.session.createProjectThread(botId: bot.id, projectId: project.id) else { return }
            self.selectThreadFromSheet(thread.id)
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
        guard let httpURL = session.resolveGeneratedContentHTTPURL(for: artifact) else { return }
        let viewer = ArtifactViewerContent(
            reference: artifact,
            url: httpURL,
            onClose: { [weak self] in self?.dismiss(animated: true) }
        )
        .dynamicTypeSize(dynamicTypeSize)
        let host = UIHostingController(rootView: viewer)
        host.sheetPresentationController?.prefersGrabberVisible = true
        present(host, animated: true)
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
