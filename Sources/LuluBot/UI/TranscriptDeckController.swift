import AppKit
import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI

/// 对话区：一个共享滚动视图，按 LRU 保活多个会话的表格，切换会话只换 `documentView`
@MainActor
final class TranscriptDeckController: NSViewController {
    let scrollView = TranscriptScrollView()
    var onDropTargetChange: (Bool) -> Void = { _ in }
    private let state: AppState
    private let context: ChatWindowContext
    private var pool = ConversationMountPool()
    private var controllers: [String: TranscriptTableController] = [:]
    private var activeKey: String?
    private var activeRef: ConversationRef?
    /// 是否已启动观察链（重显窗口触发的 viewDidAppear 不重复注册）
    private var hasStartedObserving = false
    /// 当前会话切换时通知窗口外壳（更新回到底部按钮）
    var onActiveControllerChange: (TranscriptTableController?) -> Void = { _ in }
    /// 没有会话时的空状态（侧栏空 / 独立窗口的会话已删除）
    private lazy var placeholder: NSHostingView<AnyView> = {
        let host = NSHostingView(rootView: AnyView(
            ContentUnavailableView(
                context.isStandalone ? L("对话已删除", "Chat Deleted") : L("没有 Bot", "No Bots"),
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
        // 内边距由对话面板按顶栏与输入框高度设置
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
        guard !hasStartedObserving else { return }
        hasStartedObserving = true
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
            _ = state.pendingMessageJump
            return context.ref
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeActiveConversation() }
        }
        activate(ref)
        applyPendingJumpIfNeeded()
    }

    /// 消费全局搜索发出的跨会话消息定位请求（切到目标会话后精准滚动并高亮）
    private func applyPendingJumpIfNeeded() {
        guard let request = state.pendingMessageJump,
              request.ref == activeRef,
              let controller = activeController else { return }
        state.consumePendingMessageJump(id: request.id)
        controller.jump(to: request.target)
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

/// 对话区滚动视图：接收拖入的文件、图片与链接
final class TranscriptScrollView: NSScrollView {
    /// 分栏控制器自动注入的系统滚动边缘效果视图：滚动口袋与顶部背景层
    private static let systemEdgeEffectViewNames: Set<String> = ["NSScrollPocket", "BackdropView"]

    var onDropTargetChange: (Bool) -> Void = { _ in }
    var onDrop: ([URL]) -> Void = { _ in }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL, .URL, .tiff, .png])
    }

    required init?(coder _: NSCoder) { nil }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        suppressSystemEdgeEffect(in: subview)
    }

    override func layout() {
        super.layout()
        subviews.forEach(suppressSystemEdgeEffect)
    }

    /// 聊天页已自绘上下渐隐层，隐藏系统滚动口袋避免双层叠加或硬边
    private func suppressSystemEdgeEffect(in subview: NSView) {
        guard Self.systemEdgeEffectViewNames.contains(String(describing: type(of: subview))) else { return }
        subview.isHidden = true
    }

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
