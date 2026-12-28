import AppKit
import LuluBotDesign
import SwiftUI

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
        onAvailableHeightChange: ((CGFloat) -> Void)? = nil,
        @ViewBuilder content: () -> some View
    ) -> some View {
        background(
            AnchoredPanelAnchor(
                isPresented: isPresented,
                placement: placement,
                spacing: spacing,
                anchorRect: anchorRect,
                castsMenuShadow: castsMenuShadow,
                onAvailableHeightChange: onAvailableHeightChange,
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
    let onAvailableHeightChange: ((CGFloat) -> Void)?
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
        presenter.onAvailableHeightChange = onAvailableHeightChange
        if isPresented, let content {
            // 首次展示时才创建 rootView；面板挂起后由常驻 @Observable 模型驱动内容刷新，不再每次更新重赋值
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

/// 浮层内容外壳：从锚点一侧缩放展开，并把可见内容实测尺寸回报给 presenter
private struct PanelContent: View {
    let content: AnyView
    let anchor: UnitPoint
    let appearance: PanelAppearance
    let castsMenuShadow: Bool
    let onContentSizeChange: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 浮层收起时的缩放比例
    private static let collapsedScale: CGFloat = 0.94

    var body: some View {
        content
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                onContentSizeChange(size)
            }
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
    /// frame 同步容差（pt），避免微小浮点抖动触发重复 setFrame
    private static let frameTolerance: CGFloat = 0.5

    weak var anchorView: NSView?
    var placement: AnchoredPanelPlacement = .aboveLeading
    var spacing: CGFloat = 0
    var anchorRect: ((CGSize) -> CGRect)?
    /// 像系统菜单一样在内容外投柔和阴影（@ 面板）；窗口四周留出透明余量容纳阴影
    var castsMenuShadow = false
    /// 锚点上方实际可用高度变化时回调（用于同步内容自身的 maxHeight 上限）
    var onAvailableHeightChange: ((CGFloat) -> Void)?
    /// 上一次已同步的可用高度，避免重复回调
    private var lastAvailableHeight: CGFloat?
    private var margin: CGFloat { castsMenuShadow ? DS.Popover.shadowMargin : 0 }
    private var panel: MenuPanel?
    private var host: PanelHostingController?
    private var appearance = PanelAppearance()
    /// 可见内容（不含阴影余量）的实测尺寸
    private var contentSize: CGSize = .zero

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
        if let panel, let host {
            if panel.parent !== window {
                panel.parent?.removeChildWindow(panel)
                window.addChildWindow(panel, ordered: .above)
            }
            if contentSize.width <= 0 || contentSize.height <= 0 {
                contentSize = measuredInitialSize(host: host, window: window)
            }
            reposition()
            return
        }
        let root = AnyView(
            PanelContent(
                content: content,
                anchor: scaleAnchor,
                appearance: appearance,
                castsMenuShadow: castsMenuShadow,
                onContentSizeChange: { [weak self] size in self?.contentSizeDidChange(size) }
            )
        )
        let host = PanelHostingController(rootView: root)
        let panel = MenuPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.acceptsMouseMovedEvents = true
        panel.contentViewController = host
        self.host = host
        self.panel = panel
        contentSize = measuredInitialSize(host: host, window: window)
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
        contentSize = .zero
        lastAvailableHeight = nil
        appearance.isShown = false
        // 下次显示用新的状态，收起中的窗口不受影响
        appearance = PanelAppearance()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hideDelay) {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    /// 内容尺寸变化（过滤后行数增减等）时同步调整窗口高度，底边始终锚定在输入框顶部
    private func contentSizeDidChange(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        guard abs(size.width - contentSize.width) > Self.frameTolerance
            || abs(size.height - contentSize.height) > Self.frameTolerance else { return }
        contentSize = size
        reposition()
    }

    /// 首次展示时用宿主测量结果预置尺寸，避免首帧闪烁
    private func measuredInitialSize(host: PanelHostingController, window: NSWindow) -> CGSize {
        let available = window.contentLayoutRect.size
        let proposal = NSSize(width: available.width, height: available.height - 2 * WindowLayout.edgeVerticalInset)
        let fitting = host.sizeThatFits(in: proposal)
        return CGSize(
            width: max(0, ceil(fitting.width) - 2 * margin),
            height: max(0, ceil(fitting.height) - 2 * margin)
        )
    }

    /// 按锚点在屏幕上的位置摆放浮层（屏幕坐标 y 轴向上）：底边贴锚点上方，X / Y 钳制在窗口可用区域内
    func reposition() {
        guard let panel, let anchorView, let window = anchorView.window else { return }
        var size = contentSize
        if size.width <= 0 || size.height <= 0, let host {
            size = measuredInitialSize(host: host, window: window)
            contentSize = size
        }
        let visibleSize = CGSize(width: ceil(max(0, size.width)), height: ceil(max(0, size.height)))
        guard visibleSize.width > 0, visibleSize.height > 0 else { return }
        let local = anchorRect?(anchorView.bounds.size) ?? anchorView.bounds
        let anchor = window.convertToScreen(anchorView.convert(local, to: nil))
        let limits = window.frame.insetBy(dx: 0, dy: WindowLayout.edgeVerticalInset)
        let availableHeight = AnchoredPanelLayout.availableHeight(above: anchor, spacing: spacing, limits: limits)
        if lastAvailableHeight.map({ abs($0 - availableHeight) > Self.frameTolerance }) ?? true {
            lastAvailableHeight = availableHeight
            onAvailableHeightChange?(availableHeight)
        }
        let target = AnchoredPanelLayout.panelFrame(
            visibleSize: visibleSize,
            anchor: anchor,
            placement: placement,
            spacing: spacing,
            limits: limits,
            margin: margin
        )
        guard !Self.approximatelyEqual(panel.frame, target) else { return }
        panel.setFrame(target, display: true)
    }

    private static func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) <= frameTolerance
            && abs(lhs.origin.y - rhs.origin.y) <= frameTolerance
            && abs(lhs.size.width - rhs.size.width) <= frameTolerance
            && abs(lhs.size.height - rhs.size.height) <= frameTolerance
    }
}

/// 浮动菜单窗口：不成为主窗口或关键窗口，键盘仍留在原窗口（输入框继续接收输入）
private final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// 浮层内容宿主：关闭 `preferredContentSize` 自动尺寸，完全由 presenter 按内容实测与底边锚点手动摆放 frame
private final class PanelHostingController: NSHostingController<AnyView> {
    override init(rootView: AnyView) {
        super.init(rootView: rootView)
        // 禁止 AppKit 根据 preferredContentSize 自动改窗口 frame（否则锁顶边导致列表变高往下砸、变矮往上飘）
        sizingOptions = []
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder _: NSCoder) { nil }
}
