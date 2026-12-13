import AppKit
import LuluBotDesign
import SwiftUI

/// 浮动浮层相对锚点的位置
enum AnchoredPanelPlacement {
    /// 锚点上方，左缘对齐（输入框的 @ 菜单）
    case aboveLeading
    /// 锚点上方，水平居中（输入框上方的状态提示）
    case aboveCenter
}

extension View {
    /// 在附着于当前窗口的无边框子窗口里显示浮动浮层：可以伸出所在视图的边界，不抢焦点，随窗口移动。
    /// 只承载非菜单类浮层（@ 提及、读取中提示）；菜单统一走 `LuluBotDesign` 的原生菜单渲染器。
    /// - Parameter anchorRect: 锚点在本视图坐标（左上为原点）里的范围，默认整个视图
    func anchoredPanel(
        isPresented: Bool,
        placement: AnchoredPanelPlacement,
        spacing: CGFloat = WindowLayout.popoverSpacing,
        anchorRect: ((CGSize) -> CGRect)? = nil,
        castsMenuShadow: Bool = false,
        @ViewBuilder content: () -> some View
    ) -> some View {
        background(
            AnchoredPanelAnchor(
                isPresented: isPresented,
                placement: placement,
                spacing: spacing,
                anchorRect: anchorRect,
                castsMenuShadow: castsMenuShadow,
                content: isPresented ? AnyView(content()) : nil
            )
        )
    }
}

private struct AnchoredPanelAnchor: NSViewRepresentable {
    let isPresented: Bool
    let placement: AnchoredPanelPlacement
    let spacing: CGFloat
    let anchorRect: ((CGSize) -> CGRect)?
    let castsMenuShadow: Bool
    let content: AnyView?

    func makeCoordinator() -> AnchoredPanelPresenter { AnchoredPanelPresenter() }

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onGeometryChange = { [weak presenter = context.coordinator] in presenter?.reposition() }
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        let presenter = context.coordinator
        presenter.anchorView = view
        presenter.placement = placement
        presenter.spacing = spacing
        presenter.anchorRect = anchorRect
        presenter.castsMenuShadow = castsMenuShadow
        if isPresented, let content {
            presenter.show(content)
        } else {
            presenter.hide()
        }
    }

    static func dismantleNSView(_: AnchorView, coordinator: AnchoredPanelPresenter) {
        coordinator.hide()
    }

    /// 锚点视图：翻转坐标与 SwiftUI 一致，位置变化时通知重新定位
    final class AnchorView: NSView {
        var onGeometryChange: () -> Void = {}
        override var isFlipped: Bool { true }
        override func hitTest(_: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            onGeometryChange()
        }
    }
}

/// 浮层出现 / 消失的缩放状态（与原先 SwiftUI 浮层的 scale + opacity 过渡一致）
@MainActor @Observable
private final class PanelAppearance {
    var isShown = false
}

/// 浮层内容外壳：从锚点一侧缩放展开
private struct PanelContent: View {
    let content: AnyView
    let anchor: UnitPoint
    let appearance: PanelAppearance
    let castsMenuShadow: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 浮层收起时的缩放比例
    private static let collapsedScale: CGFloat = 0.94

    var body: some View {
        content
            .shadow(
                color: .black.opacity(castsMenuShadow ? DS.Popover.shadowOpacity : 0),
                radius: DS.Popover.shadowRadius,
                y: DS.Popover.shadowOffsetY
            )
            .padding(castsMenuShadow ? DS.Popover.shadowMargin : 0)
            .scaleEffect(appearance.isShown || reduceMotion ? 1 : Self.collapsedScale, anchor: anchor)
            .opacity(appearance.isShown ? 1 : 0)
            .animation(DS.Motion.resolve(DS.Motion.popover, reduceMotion: reduceMotion), value: appearance.isShown)
    }
}

@MainActor
final class AnchoredPanelPresenter {
    /// 收起动画结束后再移除窗口的等待时长
    private static let hideDelay: TimeInterval = 0.2

    weak var anchorView: NSView?
    var placement: AnchoredPanelPlacement = .aboveLeading
    var spacing: CGFloat = 0
    var anchorRect: ((CGSize) -> CGRect)?
    /// 像系统菜单一样在内容外投柔和阴影（@ 面板）；窗口四周留出透明余量容纳阴影
    var castsMenuShadow = false
    private var margin: CGFloat { castsMenuShadow ? DS.Popover.shadowMargin : 0 }
    private var panel: MenuPanel?
    private var host: PanelHostingController?
    private var appearance = PanelAppearance()

    /// 缩放锚点：朝锚点控件的那一侧
    private var scaleAnchor: UnitPoint {
        switch placement {
        case .aboveLeading: .bottomLeading
        case .aboveCenter: .bottom
        }
    }

    // 不透传父视图的环境：整套环境里带着宿主窗口信息，内容会被画回主窗口
    func show(_ content: AnyView) {
        guard let anchorView, let window = anchorView.window else { return }
        let root = AnyView(PanelContent(content: content, anchor: scaleAnchor, appearance: appearance, castsMenuShadow: castsMenuShadow))
        if let host, let panel {
            host.rootView = root
            if panel.parent !== window {
                panel.parent?.removeChildWindow(panel)
                window.addChildWindow(panel, ordered: .above)
            }
            reposition()
            return
        }
        let host = PanelHostingController(rootView: root)
        host.onSizeChange = { [weak self] in self?.reposition() }
        let panel = MenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.contentViewController = host
        self.host = host
        self.panel = panel
        window.addChildWindow(panel, ordered: .above)
        reposition()
        panel.orderFront(nil)
        let appearance = appearance
        DispatchQueue.main.async { appearance.isShown = true }

    }

    func hide() {
        guard let panel else { return }
        self.panel = nil
        host = nil
        appearance.isShown = false
        // 下次显示用新的状态，收起中的窗口不受影响
        appearance = PanelAppearance()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay) {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    /// 按锚点在屏幕上的位置摆放浮层（屏幕坐标 y 轴向上），不超出所在窗口的上下边
    func reposition() {
        guard let panel, let host, let anchorView, let window = anchorView.window else { return }
        // 与原先窗口内浮层一致：按窗口可用区域给尺寸建议，菜单按自己的最大宽高收缩（理想尺寸会把可伸缩的菜单压窄）
        let available = window.contentLayoutRect.size
        let proposal = NSSize(width: available.width, height: available.height - 2 * WindowLayout.edgeVerticalInset)
        let fitting = host.sizeThatFits(in: proposal)
        let frameSize = NSSize(width: ceil(min(fitting.width, proposal.width)), height: ceil(min(fitting.height, proposal.height)))
        // 下面按可见内容定位，最后再把阴影余量加回窗口外框
        let size = NSSize(width: frameSize.width - 2 * margin, height: frameSize.height - 2 * margin)
        guard size.width > 0, size.height > 0 else { return }
        let local = anchorRect?(anchorView.bounds.size) ?? anchorView.bounds
        let anchor = window.convertToScreen(anchorView.convert(local, to: nil))
        var origin: NSPoint = switch placement {
        case .aboveLeading: NSPoint(x: anchor.minX, y: anchor.maxY + spacing)
        case .aboveCenter: NSPoint(x: anchor.midX - size.width / 2, y: anchor.maxY + spacing)
        }
        let limits = window.frame.insetBy(dx: 0, dy: WindowLayout.edgeVerticalInset)
        origin.y = min(max(origin.y, limits.minY), max(limits.minY, limits.maxY - size.height))
        panel.setFrame(NSRect(origin: NSPoint(x: origin.x - margin, y: origin.y - margin), size: frameSize), display: true)

    }
}

/// 浮动菜单窗口：不成为主窗口或关键窗口，键盘仍留在原窗口（输入框继续接收输入）
private final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 浮层内容宿主：同一份 SwiftUI 树既显示也测量；内容尺寸变化（菜单行数变化等）时通知重新定位
private final class PanelHostingController: NSHostingController<AnyView> {
    var onSizeChange: () -> Void = {}

    override init(rootView: AnyView) {
        super.init(rootView: rootView)
        sizingOptions = [.preferredContentSize]
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder _: NSCoder) { nil }

    override var preferredContentSize: NSSize {
        didSet { if preferredContentSize != oldValue { onSizeChange() } }
    }
}
