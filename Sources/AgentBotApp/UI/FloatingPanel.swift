import AppKit
import SwiftUI

/// 统一管理所有窗口的 macOS 27 原生工具栏与浮动层级配置（一处定义，彻底杜绝红绿灯位置与顶栏高度不一致）
enum WindowChrome {
    @MainActor
    static func apply(
        to window: NSWindow,
        toolbarIdentifier: String,
        hideTitle: Bool,
        minSize: NSSize,
        initialSize: NSSize
    ) {
        window.level = .floating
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
        window.setContentSize(initialSize)
    }
}

/// 通用单实例 SwiftUI 浮动窗口宿主（复用于「应用设置」与「Bot 信息」，消除重复的 WindowController 类）
@MainActor
final class ManagedWindow<Content: View> {
    private let toolbarIdentifier: String
    private let styleMask: NSWindow.StyleMask
    private let hideTitle: Bool
    private let minSize: NSSize
    private let initialSize: NSSize

    private(set) var window: NSWindow?
    private var hosting: NSHostingController<Content>?

    init(
        toolbarIdentifier: String,
        styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
        hideTitle: Bool = false,
        minSize: NSSize,
        initialSize: NSSize
    ) {
        self.toolbarIdentifier = toolbarIdentifier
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
        let window = NSWindow(contentViewController: controller)
        window.styleMask = styleMask
        window.title = title
        WindowChrome.apply(
            to: window,
            toolbarIdentifier: toolbarIdentifier,
            hideTitle: hideTitle,
            minSize: minSize,
            initialSize: initialSize
        )
        window.center()
        self.hosting = controller
        self.window = window

        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }
}

/// 不抢夺外部应用焦点的原生浮动聊天窗口（保障 ⌥Space 唤起时可采集前台 App 选中文字）
final class FloatingPanel: NSPanel {
    /// 首次打开的尺寸（头像栏 76 + 对话区约 640）
    static let defaultSize = NSSize(width: 720, height: 600)
    /// 最小尺寸：头像栏 76 + 对话区约 440
    private static let minPanelSize = NSSize(width: 520, height: 420)
    /// 首次打开时窗口顶部距屏幕顶部的比例
    private static let topOffsetRatio: CGFloat = 0.14

    var onEscape: (() -> Void)?
    var onResignKey: (() -> Void)?
    private var hasPositioned = false

    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(origin: .zero, size: Self.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // 窗口透明，由 SwiftUI 内容铺一层磨砂材质（见 QuickEntryView）
        isOpaque = false
        backgroundColor = .clear
        isMovableByWindowBackground = true
        hasShadow = true
        hidesOnDeactivate = false

        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = []
        contentViewController = controller
        WindowChrome.apply(
            to: self,
            toolbarIdentifier: "AgentBotChatToolbar",
            hideTitle: true,
            minSize: Self.minPanelSize,
            initialSize: Self.defaultSize
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    override func resignKey() {
        super.resignKey()
        if isVisible { onResignKey?() }
    }

    func orderFrontCentered() {
        if !hasPositioned, let visible = Self.activeScreen()?.visibleFrame {
            let w = min(Self.defaultSize.width, visible.width - 40)
            let h = min(Self.defaultSize.height, visible.height - 80)
            let top = visible.maxY - visible.height * Self.topOffsetRatio
            let origin = NSPoint(x: visible.midX - w / 2, y: max(visible.minY + 24, top - h))
            setFrame(NSRect(origin: origin, size: NSSize(width: w, height: h)), display: true)
            hasPositioned = true
        }
        orderFrontRegardless()
    }

    private static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}
