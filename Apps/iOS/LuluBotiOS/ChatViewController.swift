import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 原生 iOS 对话页控制器（直接压入 `ConversationNavigationHost` 的 `UINavigationController`）：
/// - 消息流：`ChatTranscriptCollectionController`（原生 `UICollectionView` + `TranscriptScrollEngine`）
/// - 底部栏：独立 `UIHostingController<ChatBottomDock>`，原生锚定 `view.keyboardLayoutGuide.topAnchor`，
///   配 `UIScrollEdgeElementContainerInteraction` 驱动底部柔边虚化，键盘与多行变化单路径同步 `contentInset.bottom`
/// - 顶栏：原生 `navigationItem.titleView` 胶囊 + `rightBarButtonItem` 菜单
@MainActor
final class ChatViewController: UIViewController, PHPickerViewControllerDelegate, UIDocumentPickerDelegate {
    /// 调试构建：环境变量 LULUBOT_DEBUG_OPEN_DETAIL 让打开的会话直接进入详细信息（截图验收用）
    private static var debugShowsDetail: Bool {
        #if DEBUG
        ProcessInfo.processInfo.environment["LULUBOT_DEBUG_OPEN_DETAIL"] != nil
        #else
        false
        #endif
    }

    let session: EngineSession
    let models: ConversationModels
    let conversationId: String
    private let onOpenDetail: () -> Void

    private var dynamicTypeSize: DynamicTypeSize
    private let focusBridge = ChatComposerFocusBridge()
    private let transcriptController: ChatTranscriptCollectionController
    private var dockHost: UIHostingController<AnyView>!
    private var dockHeightConstraint: NSLayoutConstraint!
    private var titleHost: UIHostingController<AnyView>!
    private var jumpButtonHost: UIHostingController<AnyView>!

    private var isObservingTarget = false
    private var hasTriggeredDebugDetail = false
    private var lastLeadFlag: Bool?
    private var lastTargetExisted = true

    private var mirror: EngineMirror { session.mirror }
    private var drafts: ComposerDrafts { session.drafts }

    init(
        session: EngineSession,
        models: ConversationModels,
        conversationId: String,
        dynamicTypeSize: DynamicTypeSize,
        onOpenDetail: @escaping () -> Void
    ) {
        self.session = session
        self.models = models
        self.conversationId = conversationId
        self.dynamicTypeSize = dynamicTypeSize
        self.onOpenDetail = onOpenDetail
        self.transcriptController = ChatTranscriptCollectionController(
            session: session,
            conversationId: conversationId,
            model: models.model(for: conversationId),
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
        setupJumpButton()
        syncTargetAvailability()
        startObservingTarget()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if Self.debugShowsDetail, !hasTriggeredDebugDetail {
            hasTriggeredDebugDetail = true
            onOpenDetail()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard dockHost.view.superview === view, !dockHost.view.isHidden else {
            transcriptController.updateBottomOverlayHeight(0)
            return
        }
        // 在 UIKit 布局/键盘动画事务内单一路径同步底栏（含键盘）占据高度，零竞态零瞬移
        let overlayHeight = max(0, view.bounds.maxY - dockHost.view.frame.minY)
        transcriptController.updateBottomOverlayHeight(overlayHeight)
    }

    /// 供 `ConversationNavigationHost` 在空闲预热与正式推入切换时通知列表状态
    func setPrewarming(_ prewarming: Bool) {
        transcriptController.markPrewarming(prewarming)
    }

    /// 系统动态字号变化：更新预编译字号缓存与全部子视图字号环境
    func updateDynamicTypeSize(_ next: DynamicTypeSize) {
        guard dynamicTypeSize != next else { return }
        dynamicTypeSize = next
        models.invalidateRendering(chatFontSize: ChatTranscriptCollectionController.chatFontSize)
        transcriptController.updateDynamicTypeSize(next)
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
        refreshTrailingMenu()
    }

    private func setupTranscript() {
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

        addChild(jumpButtonHost)
        view.addSubview(jumpButtonHost.view)
        NSLayoutConstraint.activate([
            jumpButtonHost.view.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            jumpButtonHost.view.bottomAnchor.constraint(equalTo: dockHost.view.topAnchor),
        ])
        jumpButtonHost.didMove(toParent: self)
    }

    private func makeTitleRootView() -> AnyView {
        AnyView(
            ChatHeaderCapsuleView(
                mirror: mirror,
                conversationId: conversationId,
                onOpenDetail: onOpenDetail
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeDockRootView() -> AnyView {
        AnyView(
            ChatBottomDock(
                session: session,
                conversationId: conversationId,
                focusBridge: focusBridge,
                onPickPhotos: { [weak self] in self?.presentPhotoPicker() },
                onPickFiles: { [weak self] in self?.presentFilePicker() },
                onHeightChange: { [weak self] height in self?.updateDockHeight(height) }
            )
            .dynamicTypeSize(dynamicTypeSize)
        )
    }

    private func makeJumpButtonRootView() -> AnyView {
        AnyView(
            ChatJumpToBottomHostView(scrollAway: transcriptController.scrollAwayState) { [weak self] in
                self?.transcriptController.scrollToBottomFromUserButton()
            }
            .dynamicTypeSize(dynamicTypeSize)
        )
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
            _ = mirror.groups
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isObservingTarget else { return }
                self.syncTargetAvailability()
                self.refreshTrailingMenu()
                self.observeTargetChange()
            }
        }
    }

    private func syncTargetAvailability() {
        let exists = mirror.target(for: conversationId) != nil
        guard exists != lastTargetExisted || !exists else { return }
        lastTargetExisted = exists
        transcriptController.view.isHidden = !exists
        dockHost.view.isHidden = !exists
        jumpButtonHost.view.isHidden = !exists
        if exists {
            contentUnavailableConfiguration = nil
        } else {
            var config = UIContentUnavailableConfiguration.empty()
            config.text = L("会话已删除", "Conversation Deleted")
            config.image = UIImage(systemName: "person.crop.circle.badge.xmark")
            contentUnavailableConfiguration = config
        }
    }

    private func refreshTrailingMenu() {
        guard let bot = mirror.target(for: conversationId)?.bot else {
            navigationItem.rightBarButtonItem = nil
            lastLeadFlag = nil
            return
        }
        guard navigationItem.rightBarButtonItem == nil || lastLeadFlag != bot.isLead else { return }
        lastLeadFlag = bot.isLead
        var actions: [UIAction] = [
            UIAction(
                title: L("用 Rex 打开", "Open in Rex"),
                image: UIImage(systemName: "apple.terminal.on.rectangle")
            ) { [weak self] _ in
                guard let self, let current = self.mirror.target(for: self.conversationId)?.bot else { return }
                self.session.openInRex(current)
            },
            UIAction(
                title: L("开启新话题", "New Topic"),
                image: UIImage(systemName: "plus.bubble")
            ) { [weak self] _ in
                guard let self, let current = self.mirror.target(for: self.conversationId)?.bot else { return }
                self.session.perform(.resetBotContext(current))
            },
        ]
        if !bot.isLead {
            actions.append(
                UIAction(
                    title: L("设为 Lead", "Set as Lead"),
                    image: UIImage(systemName: "star")
                ) { [weak self] _ in
                    guard let self, let current = self.mirror.target(for: self.conversationId)?.bot else { return }
                    self.session.perform(.makeLead(current))
                }
            )
        }
        let item = UIBarButtonItem(
            image: UIImage(systemName: "ellipsis"),
            menu: UIMenu(children: actions)
        )
        item.accessibilityLabel = L("更多", "More")
        navigationItem.rightBarButtonItem = item
    }

    // MARK: - 附件选择与 Artifact 预览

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
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentFilePicker() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        present(picker, animated: true)
    }

    private func presentArtifact(_ artifact: ArtifactReference) {
        guard let httpURL = session.resolveArtifactHTTPURL(for: artifact) else { return }
        let viewer = ArtifactViewerContent(
            reference: artifact,
            url: httpURL,
            externalURL: session.resolveArtifactExternalURL(for: artifact),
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
        onReady: @escaping @MainActor @Sendable (ContextAttachment) -> Void
    ) {
        let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        let typeIdentifier = isVideo ? UTType.movie.identifier : UTType.image.identifier
        provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, _ in
            guard let url else { return }
            let ext = url.pathExtension.isEmpty ? (isVideo ? "mov" : "jpg") : url.pathExtension
            let directory = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("\(isVideo ? "video" : "photo").\(ext)")
            guard (try? FileManager.default.copyItem(at: url, to: destination)) != nil else { return }
            let attachment = ContextAttachment(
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
                    ContextAttachment(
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
        isObservingTarget = false
    }
}
