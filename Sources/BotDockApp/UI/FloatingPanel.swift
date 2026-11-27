import AppKit
import SwiftUI

/// 不激活 BotDock、不抢其他应用焦点的无边框浮层（快速输入、结果、Agent 选择共用）
/// 高度随 SwiftUI 内容自适应，并保持顶边位置不变（向下生长，类似 Raycast）
final class FloatingPanel: NSPanel {
    /// 快速输入浮层宽度
    static let quickEntryWidth: CGFloat = 680
    /// 结果浮层宽度
    static let resultWidth: CGFloat = 520
    /// 浮层顶边位于屏幕可见区域高度的比例位置（自顶向下）
    private static let topOffsetRatio: CGFloat = 0.22
    /// 贴靠屏幕边缘时的间距
    private static let edgeMargin: CGFloat = 16

    /// 用户按下 Esc
    var onEscape: (() -> Void)?
    /// 失去 key 状态（点击浮层外部）时回调；为 nil 表示不自动收起
    var onResignKey: (() -> Void)?

    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.quickEntryWidth, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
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

        // 内容按理想尺寸布局、与窗口尺寸解耦，再异步调整窗口大小，避免约束更新死循环导致 AppKit 抛异常退出
        let hosting = NSHostingView(rootView: AnyView(EmptyView()))
        hosting.sizingOptions = []
        hosting.rootView = AnyView(
            rootView
                .fixedSize()
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { [weak self] size in
                    DispatchQueue.main.async { self?.resizeKeepingTop(to: size) }
                }
        )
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

    /// 内容尺寸变化时调整窗口大小，保持顶边不动
    private func resizeKeepingTop(to size: CGSize) {
        guard size.width > 0, size.height > 0, size != frame.size else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height), display: true)
    }

    /// 在鼠标所在屏幕水平居中、靠上显示（只上屏不取 key，由调用方决定何时 makeKey）
    func orderFrontCentered() {
        guard let visible = Self.activeScreen()?.visibleFrame else { return }
        let size = contentView?.fittingSize ?? frame.size
        setContentSize(size)
        let top = visible.maxY - visible.height * Self.topOffsetRatio
        setFrameOrigin(NSPoint(x: visible.midX - size.width / 2, y: top - size.height))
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
