import AppKit
import SwiftUI

/// 不激活 BotDock、不抢其他应用焦点的无边框浮层（快速输入、结果、Agent 选择共用）
/// 高度随 SwiftUI 内容自适应，并保持顶边位置不变（向下生长，类似 Raycast）
final class FloatingPanel: NSPanel {
    /// 统一聊天浮层默认与最小尺寸（支持拖动任意边缘缩放，记住用户位置与大小）
    static let chatWidth: CGFloat = 560
    static let chatHeight: CGFloat = 500
    private static let minChatWidth: CGFloat = 420
    private static let minChatHeight: CGFloat = 360
    /// 浮层顶边位于屏幕可见区域高度的比例位置（自顶向下）
    private static let topOffsetRatio: CGFloat = 0.18
    /// 贴靠屏幕边缘时的间距
    private static let edgeMargin: CGFloat = 16

    /// 用户按下 Esc
    var onEscape: (() -> Void)?
    /// 失去 key 状态（点击浮层外部）时回调；为 nil 表示不自动收起
    var onResignKey: (() -> Void)?
    private var hasPositioned: Bool = false

    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.chatWidth, height: Self.chatHeight),
            styleMask: [.borderless, .nonactivatingPanel, .resizable],
            backing: .buffered,
            defer: false
        )
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        minSize = NSSize(width: Self.minChatWidth, height: Self.minChatHeight)

        let hosting = NSHostingView(rootView: rootView)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(x: 0, y: 0, width: Self.chatWidth, height: Self.chatHeight)
        contentView = hosting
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

    /// 在鼠标所在屏幕水平居中、靠上显示（已拖动或缩放过则保持用户位置与大小）
    func orderFrontCentered() {
        if !hasPositioned, let visible = Self.activeScreen()?.visibleFrame {
            let size = NSSize(width: Self.chatWidth, height: Self.chatHeight)
            setContentSize(size)
            let top = visible.maxY - visible.height * Self.topOffsetRatio
            setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: top - size.height))
            hasPositioned = true
        }
        orderFrontRegardless()
    }

    /// 贴靠鼠标所在屏幕右上角显示（类似系统通知）
    func orderFrontTopRight() {
        guard let visible = Self.activeScreen()?.visibleFrame else { return }
        let size = contentView?.fittingSize ?? frame.size
        setContentSize(size)
        setFrameOrigin(NSPoint(
            x: visible.maxX - size.width - Self.edgeMargin,
            y: visible.maxY - size.height - Self.edgeMargin
        ))
        orderFrontRegardless()
    }

    private static func activeScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
    }
}
