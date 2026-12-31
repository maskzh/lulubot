#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import LuluBotDesign

/// 记录 `setFrame` 调用次数与最大重入深度
private final class FrameCountingPanel: NSPanel {
    private(set) var calls = 0
    private(set) var maxDepth = 0
    private var depth = 0

    override func setFrame(_ frameRect: NSRect, display flag: Bool) {
        calls += 1
        depth += 1
        maxDepth = max(maxDepth, depth)
        defer { depth -= 1 }
        super.setFrame(frameRect, display: flag)
    }
}

@MainActor
@Suite("浮窗宿主不按内容尺寸改窗口", .serialized)
struct PanelHostingSizingTests {
    /// 玻璃胶囊内容的固定尺寸
    private static let contentSize = CGSize(width: 200, height: 40)
    /// 调用方给窗口设的尺寸（与内容尺寸不同，模拟测量值与内容不一致）
    private static let panelSize = CGSize(width: 150, height: 30)

    @Test("窗口尺寸与内容不一致时，SwiftUI 不再自己 setFrame（只有调用方一次）")
    func hostingViewDoesNotResizeWindow() {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: Text("Lulu")
            .frame(width: Self.contentSize.width, height: Self.contentSize.height)
            .glassEffect(.regular, in: .capsule))
        host.sizingOptions = PanelHostingSizing.options
        let panel = FrameCountingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        SilentTestWindow.configure(panel, moveOffscreen: false)
        panel.contentView = host
        defer { panel.orderOut(nil) }

        panel.setFrame(NSRect(origin: SilentTestWindow.offscreenOrigin, size: Self.panelSize), display: true)
        panel.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))

        #expect(panel.calls == 1)
        #expect(panel.maxDepth == 1)
        #expect(panel.frame.size == Self.panelSize)
        // 调用方仍能按内容测量尺寸
        #expect(host.fittingSize == Self.contentSize)
    }
}
#endif
