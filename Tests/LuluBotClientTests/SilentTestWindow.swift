#if os(macOS)
import AppKit

/// 测试专用静默窗口：跳过 AppKit 默认的屏幕裁剪，确保窗口真正留在屏外；
/// 同时在挂载任意 Sheet 前把 Sheet 设为完全透明、无阴影、无过渡动画，避免单测在用户桌面上闪出实体窗口
private final class SilentNSWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        SilentTestWindow.silenceAppearance(sheetWindow)
        super.beginSheet(sheetWindow, completionHandler: handler)
    }
}

/// 测试专用静默窗口辅助：把测试 `NSWindow` 置于屏外、透明、禁鼠并压到底层，
/// 既保留完整的 AppKit 布局 / Sheet / 第一响应者行为，又避免跑单测时在用户桌面上闪出实体窗口
@MainActor
enum SilentTestWindow {
    /// 屏外锚点坐标：远离任意物理显示器，避免窗口落入可见桌面区域
    static let offscreenOrigin = NSPoint(x: -20_000, y: -20_000)

    /// 构造一个静默测试窗口（真正位于屏外、透明、无阴影、无过渡动画且不拦截鼠标事件，挂载其上的 Sheet 也会自动静默）
    static func make(
        size: CGSize,
        styleMask: NSWindow.StyleMask = [.titled, .closable]
    ) -> NSWindow {
        _ = NSApplication.shared
        let window = SilentNSWindow(
            contentRect: NSRect(origin: offscreenOrigin, size: size),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        configure(window, moveOffscreen: false)
        return window
    }

    /// 仅设置不可见与静默外观（不改坐标，供 Sheet 与自定义窗口复用）
    static func silenceAppearance(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.animationBehavior = .none
    }

    /// 将已有测试窗口配置为静默状态（透明、无阴影、无动画、不拦截鼠标事件；可选移至屏外）
    static func configure(_ window: NSWindow, moveOffscreen: Bool = true) {
        silenceAppearance(window)
        if moveOffscreen {
            window.setFrameOrigin(offscreenOrigin)
        }
    }

    /// 静默显示窗口（压到正常应用窗口之后，不抢占前台焦点与屏幕视觉）
    static func show(_ window: NSWindow) {
        configure(window)
        window.orderBack(nil)
    }
}
#endif
