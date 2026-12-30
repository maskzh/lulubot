import AppKit
import LuluBotDesign
import QuartzCore
import SwiftUI

/// 滚动边缘渐隐所在边缘
enum EdgeFadeEdge: Equatable, Sendable {
    case top
    case bottom
}

/// 滚动边缘渐隐曲线（纯值计算）：返回从窗口外缘（0）到内容区（1）的归一化停靠点
enum EdgeFadeCurve {
    /// 渐隐曲线各段的不透明度（底色不透明度，0 为完全透明）
    private enum Alpha {
        /// 窗口外缘：与窗口底色完全融底
        static let edge: CGFloat = 1
        /// 控件靠窗口外缘一侧
        static let controlOuter: CGFloat = 0.93
        /// 控件靠外缘 1/4 处
        static let controlQuarter: CGFloat = 0.925
        /// 控件中段：明显压淡文字，同时给 Liquid Glass 留微弱透感
        static let controlMid: CGFloat = 0.91
        /// 控件靠内缘 3/4 处
        static let controlThreeQuarter: CGFloat = 0.84
        /// 控件内缘：越过控件边缘进入羽化带
        static let controlInner: CGFloat = 0.62
        /// 羽化带 1/4 处
        static let featherQuarter: CGFloat = 0.42
        /// 羽化带中段
        static let featherMid: CGFloat = 0.18
        /// 羽化带 3/4 处
        static let featherThreeQuarter: CGFloat = 0.05
        /// 内容区内缘：完全透明
        static let inner: CGFloat = 0
    }

    /// 较矮场景的退化曲线：按比例铺满整个高度，保持边缘深、内缘透明
    private static let degradedStops: [(location: CGFloat, alpha: CGFloat)] = [
        (0, Alpha.edge),
        (0.16, Alpha.controlOuter),
        (0.36, Alpha.controlMid),
        (0.56, Alpha.controlInner),
        (0.76, Alpha.featherMid),
        (0.90, Alpha.featherThreeQuarter),
        (1, Alpha.inner),
    ]

    /// 生成渐隐停靠点：正常高度按点距保持控件与羽化带形状，较矮时退化为按比例分布
    static func stops(
        height: CGFloat,
        edgeInset: CGFloat = WindowLayout.edgeVerticalInset,
        feather: CGFloat = WindowLayout.edgeFadeFeather
    ) -> [(location: CGFloat, alpha: CGFloat)] {
        let controlSpan = height - edgeInset - feather
        guard height > 0, controlSpan > 0 else { return degradedStops }
        // 以「距离窗口外缘的点数」描述曲线：窗口外缘 → 控件外缘与中段 → 控件内缘 → 羽化带 → 内容区
        let profile: [(distance: CGFloat, alpha: CGFloat)] = [
            (0, Alpha.edge),
            (edgeInset, Alpha.controlOuter),
            (edgeInset + controlSpan * 0.25, Alpha.controlQuarter),
            (edgeInset + controlSpan * 0.5, Alpha.controlMid),
            (edgeInset + controlSpan * 0.75, Alpha.controlThreeQuarter),
            (edgeInset + controlSpan, Alpha.controlInner),
            (edgeInset + controlSpan + feather * 0.25, Alpha.featherQuarter),
            (edgeInset + controlSpan + feather * 0.5, Alpha.featherMid),
            (edgeInset + controlSpan + feather * 0.75, Alpha.featherThreeQuarter),
            (height, Alpha.inner),
        ]
        return profile.map { (location: min(max($0.distance / height, 0), 1), alpha: $0.alpha) }
    }
}

/// 滚动边缘渐隐层（AppKit）：自绘页面底色的非线性渐变，不拦截点击、滚轮、拖拽与文本选择
final class EdgeFadeView: NSView {
    private let edge: EdgeFadeEdge
    private let edgeInset: CGFloat
    private let feather: CGFloat
    private let color: () -> NSColor

    init(
        edge: EdgeFadeEdge,
        edgeInset: CGFloat = WindowLayout.edgeVerticalInset,
        feather: CGFloat = WindowLayout.edgeFadeFeather,
        color: @escaping () -> NSColor = { DS.Surface.pageBackgroundNSColor }
    ) {
        self.edge = edge
        self.edgeInset = edgeInset
        self.feather = feather
        self.color = color
        super.init(frame: .zero)
        wantsLayer = true
    }

    required init?(coder _: NSCoder) { nil }

    /// 不拦截任何交互事件，点击、滚轮、拖拽与文本选择都落到下方滚动视图
    override func hitTest(_: NSPoint) -> NSView? { nil }

    override var wantsUpdateLayer: Bool { true }

    override func makeBackingLayer() -> CALayer {
        CAGradientLayer()
    }

    override func layout() {
        super.layout()
        applyGradient()
    }

    override func updateLayer() {
        super.updateLayer()
        applyGradient()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 解析当前外观下的底色并写入渐变；尺寸变化与外观切换时都会重算
    private func applyGradient() {
        guard let gradient = layer as? CAGradientLayer else { return }
        let stops = EdgeFadeCurve.stops(height: bounds.height, edgeInset: edgeInset, feather: feather)
        var background = NSColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let resolved = color()
            background = resolved.usingColorSpace(.sRGB) ?? resolved
        }
        // AppKit 非翻转坐标系 y=0 在底部、y=1 在顶部；location 0 始终落在窗口外缘
        gradient.startPoint = edge == .top ? CGPoint(x: 0.5, y: 1) : CGPoint(x: 0.5, y: 0)
        gradient.endPoint = edge == .top ? CGPoint(x: 0.5, y: 0) : CGPoint(x: 0.5, y: 1)
        gradient.colors = stops.map {
            background.withAlphaComponent(background.alphaComponent * $0.alpha).cgColor
        }
        gradient.locations = stops.map { NSNumber(value: Double($0.location)) }
    }
}

/// 滚动边缘渐隐层（SwiftUI）：与 `EdgeFadeView` 共用同一份 `EdgeFadeCurve`
struct EdgeFadeOverlay: View {
    let edge: EdgeFadeEdge
    let height: CGFloat
    var edgeInset: CGFloat = WindowLayout.edgeVerticalInset
    var feather: CGFloat = WindowLayout.edgeFadeFeather
    var color: Color = DS.Surface.pageBackground

    var body: some View {
        let stops = EdgeFadeCurve.stops(height: height, edgeInset: edgeInset, feather: feather)
        LinearGradient(
            stops: stops.map { .init(color: color.opacity($0.alpha), location: $0.location) },
            startPoint: edge == .top ? .top : .bottom,
            endPoint: edge == .top ? .bottom : .top
        )
        .frame(height: height)
        .ignoresSafeArea(edges: edge == .top ? .top : .bottom)
        .allowsHitTesting(false)
    }
}

extension View {
    /// 在指定边缘叠加与窗口底色无缝融合的渐隐层（不拦截点击），可一行复用到任意 Mac 页面
    func edgeFade(
        _ edge: EdgeFadeEdge,
        height: CGFloat = WindowLayout.topFadeHeight,
        edgeInset: CGFloat = WindowLayout.edgeVerticalInset,
        feather: CGFloat = WindowLayout.edgeFadeFeather,
        color: Color = DS.Surface.pageBackground
    ) -> some View {
        overlay(alignment: edge == .top ? .top : .bottom) {
            EdgeFadeOverlay(edge: edge, height: height, edgeInset: edgeInset, feather: feather, color: color)
        }
    }
}

/// 隐藏分栏控制器自动注入的系统滚动边缘效果视图（滚动口袋与背景层），由侧栏与对话区滚动视图共用
class ScrollPocketSuppressingScrollView: NSScrollView {
    /// macOS 26/27 AppKit 自动注入的系统滚动边缘效果私有视图类名
    private static let systemEdgeEffectViewNames: Set<String> = ["NSScrollPocket", "BackdropView"]

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        suppressSystemEdgeEffect(in: subview)
    }

    override func layout() {
        super.layout()
        subviews.forEach(suppressSystemEdgeEffect)
    }

    /// 隐藏直接子视图中的系统滚动口袋与顶部背景层，避免与自绘边缘渐隐双层叠加或出现硬边
    private func suppressSystemEdgeEffect(in subview: NSView) {
        guard Self.systemEdgeEffectViewNames.contains(String(describing: type(of: subview))) else { return }
        subview.isHidden = true
    }
}
