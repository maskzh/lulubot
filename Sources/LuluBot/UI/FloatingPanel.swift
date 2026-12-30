import AppKit
import QuickLookUI
import LuluBotDesign
import SwiftUI

/// 统一管理所有窗口的 macOS 27 原生工具栏与浮动层级配置（一处定义，彻底杜绝红绿灯位置与顶栏高度不一致）
enum WindowChrome {
    /// 首次打开时窗口顶部距屏幕顶部的比例
    private static let topOffsetRatio: CGFloat = 0.14

    @MainActor
    static func apply(
        to window: NSWindow,
        toolbarIdentifier: String,
        hideTitle: Bool,
        minSize: NSSize,
        initialSize: NSSize,
        level: NSWindow.Level = .normal
    ) {
        window.level = level
        window.styleMask.insert(.fullSizeContentView)
        window.isReleasedWhenClosed = false
        window.minSize = minSize

        // SwiftUI 已装好自己的工具栏时不能覆盖，否则工具栏项要等到下次刷新才出现
        if window.toolbar == nil {
            let toolbar = NSToolbar(identifier: toolbarIdentifier)
            toolbar.displayMode = .iconOnly
            window.toolbar = toolbar
        }
        window.toolbarStyle = .unified
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.titleVisibility = hideTitle ? .hidden : .visible
        window.backgroundColor = DS.Surface.pageBackgroundNSColor
        window.setContentSize(initialSize)
    }

    /// 首次展示时在鼠标所在屏幕居中偏上定位，支持多窗错位级联
    @MainActor
    static func positionCentered(_ window: NSWindow, preferredSize: NSSize, cascadeIndex: Int = 0) {
        guard let visible = activeScreen()?.visibleFrame else { return }
        let w = min(preferredSize.width, visible.width - 40)
        let h = min(preferredSize.height, visible.height - 80)
        let top = visible.maxY - visible.height * topOffsetRatio
        let cascadeOffset = CGFloat(cascadeIndex % 6) * 28
        let x = min(visible.maxX - w - 20, visible.midX - w / 2 + cascadeOffset)
        let y = max(visible.minY + 24, top - h - cascadeOffset)
        window.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: NSSize(width: w, height: h)), display: true)
    }

    /// 点击侧栏搜索框以外区域时立刻失焦退出编辑（聊天输入框 ComposerNSTextView 不受影响）
    @MainActor
    static func resignSearchFieldIfNeeded(in window: NSWindow, event: NSEvent) {
        guard event.type == .leftMouseDown,
              let text = window.firstResponder as? NSText,
              let searchField = text.delegate as? NSSearchField else { return }
        let hit = window.contentView?.superview?.hitTest(event.locationInWindow)
        if hit == nil || (hit !== text && !hit!.isDescendant(of: searchField)) {
            window.makeFirstResponder(nil)
        }
    }

    @MainActor
    private static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}

/// 通用单实例 SwiftUI 浮动窗口宿主（复用于「应用设置」与「Bot 信息」，消除重复的 WindowController 类）
@MainActor
final class ManagedWindow<Content: View> {
    private let toolbarIdentifier: String
    private let frameAutosaveName: String?
    private let styleMask: NSWindow.StyleMask
    private let hideTitle: Bool
    private let minSize: NSSize
    private let initialSize: NSSize

    private(set) var window: NSWindow?
    private var hosting: NSHostingController<Content>?

    init(
        toolbarIdentifier: String,
        frameAutosaveName: String? = nil,
        styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        hideTitle: Bool = false,
        minSize: NSSize,
        initialSize: NSSize
    ) {
        self.toolbarIdentifier = toolbarIdentifier
        self.frameAutosaveName = frameAutosaveName
        self.styleMask = styleMask
        self.hideTitle = hideTitle
        self.minSize = minSize
        self.initialSize = initialSize
    }

    func show(title: String, rootView: Content) {
        if let window, let hosting {
            hosting.rootView = rootView
            window.title = title
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            return
        }

        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = []
        let window = FocusReleasingWindow(contentViewController: controller)
        window.styleMask = styleMask
        window.title = title
        WindowChrome.apply(
            to: window,
            toolbarIdentifier: toolbarIdentifier,
            hideTitle: hideTitle,
            minSize: minSize,
            initialSize: initialSize
        )
        if let frameAutosaveName {
            let restored = window.setFrameUsingName(frameAutosaveName)
            window.setFrameAutosaveName(frameAutosaveName)
            if !restored { window.center() }
        } else {
            window.center()
        }
        self.hosting = controller
        self.window = window

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        // AppKit 打开窗口时会自动聚焦第一个输入框，这里清掉
        DispatchQueue.main.async { window.makeFirstResponder(nil) }
    }

    func close() {
        window?.close()
    }
}

/// 点击输入框以外的地方时结束编辑（AppKit 默认点空白处输入框不失焦，光标一直闪）
final class FocusReleasingWindow: NSWindow {
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, firstResponder is NSText,
           !isTextInput(contentView?.superview?.hitTest(event.locationInWindow)) {
            makeFirstResponder(nil)
        }
        super.sendEvent(event)
    }

    private func isTextInput(_ view: NSView?) -> Bool {
        guard let view else { return false }
        return sequence(first: view, next: \.superview).contains { $0 is NSText || $0 is NSTextField }
    }
}

/// 标准原生主聊天窗口（支持系统全屏，按系统标准窗口处理，不响应 Esc 关闭）
final class MainChatWindow: NSWindow {
    /// 主窗口首次打开的尺寸（260pt 侧栏 + 主内容区）
    static var defaultSize: NSSize { WindowLayout.mainDefaultSize }
    /// 主窗口最小尺寸
    static var defaultMinSize: NSSize { WindowLayout.mainMinSize }
    /// 主窗口默认行为：标准应用窗口，支持系统全屏主窗且不叠在其他应用的全屏 Space 上方
    private static let mainCollectionBehavior: NSWindow.CollectionBehavior = [.managed, .fullScreenPrimary]

    private var hasPositioned = false
    private let preferredInitialSize: NSSize

    convenience init<Content: View>(
        rootView: Content,
        toolbarIdentifier: String = "LuluBotChatToolbar",
        frameAutosaveName: String? = nil,
        initialSize: NSSize = MainChatWindow.defaultSize,
        minSize: NSSize = MainChatWindow.defaultMinSize
    ) {
        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = []
        self.init(
            contentViewController: controller,
            toolbarIdentifier: toolbarIdentifier,
            frameAutosaveName: frameAutosaveName,
            initialSize: initialSize,
            minSize: minSize
        )
    }

    init(
        contentViewController controller: NSViewController,
        toolbarIdentifier: String = "LuluBotChatToolbar",
        frameAutosaveName: String? = nil,
        initialSize: NSSize = MainChatWindow.defaultSize,
        minSize: NSSize = MainChatWindow.defaultMinSize
    ) {
        self.preferredInitialSize = initialSize
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        collectionBehavior = Self.mainCollectionBehavior
        // 窗口只从标题栏 / 工具栏拖动，不开启整窗背景拖动，避免拖动滚动区与列表时被窗口拖动接管
        isMovableByWindowBackground = false
        hasShadow = true

        contentViewController = controller
        WindowChrome.apply(
            to: self,
            toolbarIdentifier: toolbarIdentifier,
            hideTitle: true,
            minSize: minSize,
            initialSize: initialSize
        )
        if let frameAutosaveName {
            if setFrameUsingName(frameAutosaveName) {
                hasPositioned = true
            }
            setFrameAutosaveName(frameAutosaveName)
        }
        // 全屏时隐藏用于对齐窗口态红绿灯的空 NSToolbar，避免系统在顶部叠出一道空白工具栏遮挡侧栏与会话顶栏
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(handleWillEnterFullScreen), name: NSWindow.willEnterFullScreenNotification, object: self)
        center.addObserver(self, selector: #selector(handleRestoreToolbarAfterFullScreen), name: NSWindow.willExitFullScreenNotification, object: self)
        center.addObserver(self, selector: #selector(handleRestoreToolbarAfterFullScreen), name: NSWindow.didExitFullScreenNotification, object: self)
    }

    @objc private func handleWillEnterFullScreen() {
        toolbar?.isVisible = false
    }

    @objc private func handleRestoreToolbarAfterFullScreen() {
        toolbar?.isVisible = true
    }

    override func sendEvent(_ event: NSEvent) {
        WindowChrome.resignSearchFieldIfNeeded(in: self, event: event)
        super.sendEvent(event)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPresenter.shared.attach(to: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPresenter.shared.detach(from: panel)
        }
    }

    func orderFrontCentered(cascadeIndex: Int = 0) {
        if !hasPositioned {
            WindowChrome.positionCentered(self, preferredSize: preferredInitialSize, cascadeIndex: cascadeIndex)
            hasPositioned = true
        }
        makeKeyAndOrderFront(nil)
    }
}

/// 不抢夺外部应用焦点的原生浮动聊天窗口（用于 Bot 独立窗口与项目独立窗口，支持在全屏 Space 上方打开）
final class FloatingPanel: NSPanel {
    /// Bot 独立窗口首次打开的尺寸（无左侧栏）
    static var standaloneDefaultSize: NSSize { WindowLayout.standaloneDefaultSize }
    /// Bot 独立窗口最小尺寸
    static var standaloneMinSize: NSSize { WindowLayout.standaloneMinSize }
    /// 独立窗口未置顶：允许在全屏 Space 上方打开，并移至当前 Space
    private static let standaloneCollectionBehavior: NSWindow.CollectionBehavior = [.moveToActiveSpace, .managed, .fullScreenAuxiliary]
    /// 独立窗口置顶态：悬浮置顶并跟随所有 Space（含全屏 Space）
    private static let pinnedCollectionBehavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .managed, .fullScreenAuxiliary]

    var onEscape: (() -> Void)?
    /// 窗口关闭（红绿灯关闭按钮 / 程序调用 `close`）时的清理回调
    var onClose: (() -> Void)?
    private var hasPositioned = false
    private let preferredInitialSize: NSSize

    convenience init<Content: View>(
        rootView: Content,
        toolbarIdentifier: String = "LuluBotChatToolbar",
        frameAutosaveName: String? = nil,
        initialSize: NSSize = FloatingPanel.standaloneDefaultSize,
        minSize: NSSize = FloatingPanel.standaloneMinSize
    ) {
        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = []
        self.init(
            contentViewController: controller,
            toolbarIdentifier: toolbarIdentifier,
            frameAutosaveName: frameAutosaveName,
            initialSize: initialSize,
            minSize: minSize
        )
    }

    init(
        contentViewController controller: NSViewController,
        toolbarIdentifier: String = "LuluBotChatToolbar",
        frameAutosaveName: String? = nil,
        initialSize: NSSize = FloatingPanel.standaloneDefaultSize,
        minSize: NSSize = FloatingPanel.standaloneMinSize
    ) {
        self.preferredInitialSize = initialSize
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        collectionBehavior = Self.standaloneCollectionBehavior
        isFloatingPanel = true
        // 遵循 macOS 原生窗口表面与系统外观/液态玻璃/降低透明度设置
        // 窗口只从标题栏 / 工具栏拖动，不开启整窗背景拖动，避免拖动滚动区与列表时被窗口拖动接管
        isMovableByWindowBackground = false
        hasShadow = true
        hidesOnDeactivate = false

        contentViewController = controller
        WindowChrome.apply(
            to: self,
            toolbarIdentifier: toolbarIdentifier,
            hideTitle: true,
            minSize: minSize,
            initialSize: initialSize
        )
        if let frameAutosaveName {
            if setFrameUsingName(frameAutosaveName) {
                hasPositioned = true
            }
            setFrameAutosaveName(frameAutosaveName)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 独立窗口置顶开关：置顶时使用 `.floating` 层级并跟随所有 Space，取消置顶恢复普通层级与单 Space
    var isPinned: Bool {
        get { level == .floating }
        set {
            level = newValue ? .floating : .normal
            collectionBehavior = newValue ? Self.pinnedCollectionBehavior : Self.standaloneCollectionBehavior
            if newValue, isVisible {
                orderFrontRegardless()
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func sendEvent(_ event: NSEvent) {
        WindowChrome.resignSearchFieldIfNeeded(in: self, event: event)
        super.sendEvent(event)
    }

    override func close() {
        let wasVisible = isVisible
        super.close()
        if wasVisible { onClose?() }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        true
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPresenter.shared.attach(to: panel)
        }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            QuickLookPresenter.shared.detach(from: panel)
        }
    }

    func orderFrontCentered(cascadeIndex: Int = 0) {
        if !hasPositioned {
            WindowChrome.positionCentered(self, preferredSize: preferredInitialSize, cascadeIndex: cascadeIndex)
            hasPositioned = true
        }
        orderFrontRegardless()
    }
}
