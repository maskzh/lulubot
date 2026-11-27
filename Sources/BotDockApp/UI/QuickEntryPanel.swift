import AppKit
import SwiftUI

/// 不抢占其他应用焦点的全局悬浮输入面板（类似 Spotlight / Raycast）
final class QuickEntryPanel: NSPanel {
    /// 浮窗默认宽度
    static let defaultWidth: CGFloat = 620
    /// 浮窗默认高度
    static let defaultHeight: CGFloat = 250

    var onEscape: (() -> Void)?

    init<Content: View>(contentView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.defaultWidth, height: Self.defaultHeight),
            styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.isFloatingPanel = true
        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        self.titleVisibility = .hidden
        self.titlebarAppearsTransparent = true
        self.isMovableByWindowBackground = true
        self.backgroundColor = .clear
        self.isOpaque = false
        self.hasShadow = true
        self.standardWindowButton(.closeButton)?.isHidden = true
        self.standardWindowButton(.miniaturizeButton)?.isHidden = true
        self.standardWindowButton(.zoomButton)?.isHidden = true

        let hosting = NSHostingView(rootView: contentView)
        hosting.wantsLayer = true
        hosting.layer?.cornerRadius = 14
        hosting.layer?.masksToBounds = true
        self.contentView = hosting
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }

    func showCenteredOnActiveScreen() {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouseLoc, $0.frame, false) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            let x = frame.midX - Self.defaultWidth / 2
            let y = frame.midY + frame.height * 0.12 - Self.defaultHeight / 2
            setFrameOrigin(NSPoint(x: x, y: y))
        }
        orderFrontRegardless()
        makeKey()
    }
}
