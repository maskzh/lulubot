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

/// 不抢夺外部应用焦点的原生浮动聊天窗口（复用于主聊天窗口与 Bot 独立窗口）
final class FloatingPanel: NSPanel {
    /// 主窗口首次打开的尺寸（99pt 头像栏 + 对话区）
    static let defaultSize = NSSize(width: 720, height: 600)
    /// 主窗口最小尺寸
    static let defaultMinSize = NSSize(width: 520, height: 420)
    /// Bot 独立窗口首次打开的尺寸（无左侧栏）
    static let standaloneDefaultSize = NSSize(width: 620, height: 560)
    /// Bot 独立窗口最小尺寸
    static let standaloneMinSize = NSSize(width: 440, height: 400)
    /// 首次打开时窗口顶部距屏幕顶部的比例
    private static let topOffsetRatio: CGFloat = 0.14

    var onEscape: (() -> Void)?
    private var hasPositioned = false
    private let preferredInitialSize: NSSize

    init<Content: View>(
        rootView: Content,
        toolbarIdentifier: String = "AgentBotChatToolbar",
        initialSize: NSSize = FloatingPanel.defaultSize,
        minSize: NSSize = FloatingPanel.defaultMinSize
    ) {
        self.preferredInitialSize = initialSize
        super.init(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // 显式指定 .managed 覆盖 NSPanel 默认的 .transient，防止三指上滑进入调度中心（Mission Control）时窗口隐藏
        collectionBehavior = [.canJoinAllSpaces, .managed, .fullScreenAuxiliary]
        // 遵循 macOS 原生窗口表面与系统外观/液态玻璃/降低透明度设置
        isMovableByWindowBackground = true
        hasShadow = true
        hidesOnDeactivate = false

        let controller = NSHostingController(rootView: rootView)
        controller.sizingOptions = []
        contentViewController = controller
        WindowChrome.apply(
            to: self,
            toolbarIdentifier: toolbarIdentifier,
            hideTitle: true,
            minSize: minSize,
            initialSize: initialSize
        )
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// 独立窗口置顶开关：置顶时使用 `.floating` 层级，取消置顶恢复普通 `.normal` 层级
    var isPinned: Bool {
        get { level == .floating }
        set {
            level = newValue ? .floating : .normal
            if newValue, isVisible {
                orderFrontRegardless()
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    func orderFrontCentered(cascadeIndex: Int = 0) {
        if !hasPositioned, let visible = Self.activeScreen()?.visibleFrame {
            let w = min(preferredInitialSize.width, visible.width - 40)
            let h = min(preferredInitialSize.height, visible.height - 80)
            let top = visible.maxY - visible.height * Self.topOffsetRatio
            let cascadeOffset = CGFloat(cascadeIndex % 6) * 28
            let x = min(visible.maxX - w - 20, visible.midX - w / 2 + cascadeOffset)
            let y = max(visible.minY + 24, top - h - cascadeOffset)
            setFrame(NSRect(origin: NSPoint(x: x, y: y), size: NSSize(width: w, height: h)), display: true)
            hasPositioned = true
        }
        orderFrontRegardless()
    }

    private static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}
