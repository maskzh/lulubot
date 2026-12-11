#if os(macOS)
import AppKit
import SwiftUI

/// 对话内详情 popover 的放置：在聊天消息区（转录滚动区去掉顶栏、输入框遮挡后的可见范围）里展开，不伸到侧栏或窗口外，箭头对准触发元素中心。
/// 系统 popover 只保证不超出屏幕：打开前先量好消息区，定下上下方向与可用高度；弹出后再把 popover 窗口横向挪进消息区，
/// 系统会让箭头继续指向锚点（触发元素中心）。
struct ContainedPopoverPlacement: Equatable {
    /// popover 朝哪边展开：`.bottom` 在锚点下方，`.top` 在上方
    let arrowEdge: Edge
    /// 锚点在触发视图本地坐标（左上为原点）里的范围：整个宽度、可见部分的高度
    let anchor: CGRect
    /// 内容可用的最大高度（不超过调用方给的上限，放不下时压到可用空间）
    let maxHeight: CGFloat

    /// popover 与消息区上下边缘保留的间距
    static let areaMargin: CGFloat = 8
    /// popover 箭头与外框占用的额外高度
    static let chromeHeight: CGFloat = 20
    /// 空间再紧也保留的最小内容高度，避免压成一条缝
    static let minContentHeight: CGFloat = 120

    /// - Parameters:
    ///   - anchorFrame: 触发视图在窗口坐标（左下为原点）里的范围
    ///   - area: 消息区在窗口坐标里的可见范围
    ///   - maxHeight: popover 内容的最大高度
    static func compute(anchorFrame: CGRect, area: CGRect, maxHeight: CGFloat) -> ContainedPopoverPlacement {
        let area = area.insetBy(dx: 0, dy: areaMargin)
        // 触发视图可能比消息区高（长卡片）或部分滚出，只取可见部分做锚点
        let minY = min(max(anchorFrame.minY, area.minY), area.maxY)
        let maxY = max(min(anchorFrame.maxY, area.maxY), minY)
        let below = minY - area.minY - chromeHeight
        let above = area.maxY - maxY - chromeHeight
        let opensBelow = below >= maxHeight || (above < maxHeight && below >= above)
        let height = min(maxHeight, max(minContentHeight, opensBelow ? below : above))
        let anchor = CGRect(x: 0, y: anchorFrame.maxY - maxY, width: anchorFrame.width, height: maxY - minY)
        return ContainedPopoverPlacement(arrowEdge: opensBelow ? .bottom : .top, anchor: anchor, maxHeight: height)
    }

    /// popover 窗口横向收进消息区后的 x（屏幕坐标）；窗口自带的透明阴影边当作与消息区边缘的间距。
    /// 消息区比 popover 还窄时居中
    static func clampedOriginX(popoverFrame: CGRect, area: CGRect) -> CGFloat {
        guard popoverFrame.width <= area.width else { return area.midX - popoverFrame.width / 2 }
        return min(max(popoverFrame.minX, area.minX), area.maxX - popoverFrame.width)
    }
}

extension View {
    /// 对话内详情 popover：在聊天消息区里展开（见 `ContainedPopoverPlacement`），`content` 收到可用的最大高度
    func containedPopover<Content: View>(
        isPresented: Binding<Bool>,
        maxHeight: CGFloat,
        @ViewBuilder content: @escaping (CGFloat) -> Content
    ) -> some View {
        modifier(ContainedPopoverModifier(isPresented: isPresented, maxHeight: maxHeight, detail: content))
    }
}

private struct ContainedPopoverModifier<Detail: View>: ViewModifier {
    @Binding var isPresented: Bool
    let maxHeight: CGFloat
    let detail: (CGFloat) -> Detail

    @State private var probe = ContainedPopoverProbe()
    /// 本次打开时算好的放置；为 nil 时不弹出，保证 popover 一出现就在正确位置
    @State private var placement: ContainedPopoverPlacement?

    func body(content: Content) -> some View {
        content
            .background(ContainedPopoverProbeView(probe: probe))
            .popover(
                isPresented: Binding(
                    get: { isPresented && placement != nil },
                    set: { if !$0 { isPresented = false } }
                ),
                attachmentAnchor: .rect(.rect(placement?.anchor ?? .zero)),
                arrowEdge: placement?.arrowEdge
            ) {
                detail(placement?.maxHeight ?? maxHeight)
                    .background(PopoverWindowClamp(area: { [probe] in probe.messageAreaOnScreen() }))
            }
            .onChange(of: isPresented, initial: true) { _, shown in
                placement = shown ? probe.placement(maxHeight: maxHeight) : nil
            }
    }
}

/// 记住触发视图对应的 NSView，用它量窗口里的位置与消息区
@MainActor
private final class ContainedPopoverProbe {
    weak var view: NSView?

    func placement(maxHeight: CGFloat) -> ContainedPopoverPlacement {
        guard let view, let window = view.window else {
            // 还没进窗口时退回系统默认：锚点为整个视图、方向交给系统
            return ContainedPopoverPlacement(arrowEdge: .bottom, anchor: view?.bounds ?? .zero, maxHeight: maxHeight)
        }
        return ContainedPopoverPlacement.compute(
            anchorFrame: view.convert(view.bounds, to: nil),
            area: Self.messageArea(of: view) ?? window.contentLayoutRect,
            maxHeight: maxHeight
        )
    }

    /// 消息区在屏幕坐标里的范围
    func messageAreaOnScreen() -> CGRect? {
        guard let view, let window = view.window else { return nil }
        return window.convertToScreen(Self.messageArea(of: view) ?? window.contentLayoutRect)
    }

    /// 消息区：最外层的滚动区（转录列表）可见范围，去掉顶栏、输入框占用的 contentInsets
    private static func messageArea(of view: NSView) -> CGRect? {
        var outermost: NSScrollView?
        var current = view.superview
        while let candidate = current {
            if let scrollView = candidate as? NSScrollView { outermost = scrollView }
            current = candidate.superview
        }
        guard let clip = outermost?.contentView else { return nil }
        var area = clip.convert(clip.bounds, to: nil)
        let insets = clip.contentInsets
        area.origin.y += insets.bottom
        area.size.height -= insets.top + insets.bottom
        return area
    }
}

private struct ContainedPopoverProbeView: NSViewRepresentable {
    let probe: ContainedPopoverProbe

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        probe.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        probe.view = view
    }
}

/// 挂在 popover 内容里：popover 窗口出现、改尺寸或被系统重新定位（如对话滚动）时，把它横向挪回消息区
private struct PopoverWindowClamp: NSViewRepresentable {
    let area: () -> CGRect?

    func makeNSView(context: Context) -> ClampView {
        ClampView()
    }

    func updateNSView(_ view: ClampView, context: Context) {
        view.area = area
    }

    final class ClampView: NSView {
        var area: () -> CGRect? = { nil }
        /// 当前监听的 popover 窗口
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            if let observedWindow {
                center.removeObserver(self, name: NSWindow.didResizeNotification, object: observedWindow)
                center.removeObserver(self, name: NSWindow.didMoveNotification, object: observedWindow)
                center.removeObserver(self, name: NSPopover.didShowNotification, object: nil)
            }
            observedWindow = window
            guard let window else { return }
            center.addObserver(self, selector: #selector(windowFrameDidChange), name: NSWindow.didResizeNotification, object: window)
            center.addObserver(self, selector: #selector(windowFrameDidChange), name: NSWindow.didMoveNotification, object: window)
            center.addObserver(self, selector: #selector(popoverDidShow(_:)), name: NSPopover.didShowNotification, object: nil)
            // 系统在本轮布局里才定好 popover 位置，下一轮再挪
            DispatchQueue.main.async { [weak self] in self?.clamp() }
        }

        @objc private func windowFrameDidChange() {
            clamp()
        }

        /// 弹出动画期间挪窗口时 popover 还没定箭头位置，之后会按它原先居中的位置定；
        /// 弹出完成后让它按当前窗口位置重新瞄准箭头（私有接口，系统去掉时箭头保持居中）
        @objc private func popoverDidShow(_ note: Notification) {
            guard let popover = note.object as? NSPopover,
                  let window, popover.contentViewController?.view.window === window else { return }
            clamp()
            let selector = NSSelectorFromString("_updateAnchorPoint")
            if popover.responds(to: selector) { popover.perform(selector) }
        }

        private func clamp() {
            guard let window, let area = area() else { return }
            let x = ContainedPopoverPlacement.clampedOriginX(popoverFrame: window.frame, area: area)
            // 只在确实需要时挪，挪动本身触发的 didMove 会走到这里直接返回
            guard abs(x - window.frame.minX) > 0.5 else { return }
            // 用 setFrame 而不是 setFrameOrigin：系统只在前者里按新位置重新瞄准箭头
            var frame = window.frame
            frame.origin.x = x
            window.setFrame(frame, display: true)
        }
    }
}
#endif
