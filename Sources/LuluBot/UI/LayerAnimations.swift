import AppKit
import SwiftUI

// 常驻循环动画统一用 Core Animation 实现：动画在渲染服务器里跑，不经过 SwiftUI。
// SwiftUI 的逐帧动画（TimelineView(.animation)、repeatForever）会让整个窗口（长对话、可交互玻璃）每帧更新，
// Bot 工作时主线程占用约 50%，滚动不跟手。

/// 工作中状态圆点的呼吸动画（明暗与大小同步起伏）
struct BreathingDot: NSViewRepresentable {
    let color: Color
    /// 一次完整呼吸（亮 → 暗 → 亮）的时长（秒）
    let period: TimeInterval
    let minOpacity: Float
    let minScale: CGFloat
    /// 相位偏移（秒）：多个圆点错开呼吸，形成依次跳动的效果
    var phaseOffset: TimeInterval = 0

    func makeNSView(context: Context) -> BreathingDotView {
        BreathingDotView()
    }

    func updateNSView(_ view: BreathingDotView, context: Context) {
        view.configure(color: NSColor(color), period: period, minOpacity: minOpacity, minScale: minScale, phaseOffset: phaseOffset)
    }
}

final class BreathingDotView: NSView {
    private let dot = CALayer()
    private var color = NSColor.clear
    private var animation: CAAnimationGroup?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(dot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(color: NSColor, period: TimeInterval, minOpacity: Float, minScale: CGFloat, phaseOffset: TimeInterval = 0) {
        self.color = color
        applyColor()
        guard animation?.duration != period / 2 else { return }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 1
        opacity.toValue = minOpacity
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = minScale
        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        // 半个周期由亮到暗，自动反向回到亮
        group.duration = period / 2
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        group.isRemovedOnCompletion = false
        group.timeOffset = phaseOffset
        animation = group
        dot.add(group, forKey: "breath")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.frame = bounds
        dot.cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.backgroundColor = color.cgColor
        }
    }
}

/// 扫光状态文字：底字为次要色，一道高光从左向右循环扫过字形
struct ShimmerLabel: NSViewRepresentable {
    let text: String

    /// 与 SwiftUI 的 .callout.weight(.medium) 一致
    static var font: NSFont {
        NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    }

    func makeNSView(context: Context) -> ShimmerLabelView {
        ShimmerLabelView()
    }

    func updateNSView(_ view: ShimmerLabelView, context: Context) {
        view.text = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShimmerLabelView, context: Context) -> CGSize? {
        let size = nsView.intrinsicContentSize
        return CGSize(width: min(proposal.width ?? size.width, size.width), height: size.height)
    }
}

final class ShimmerLabelView: NSView {
    /// 扫一遍的时长（秒）
    private static let sweepDuration: CFTimeInterval = 1.5
    /// 高光带宽度占文字宽度的比例
    private static let bandRatio: CGFloat = 0.65
    /// 高光起点、终点（占文字宽度的比例，高光带左缘）
    private static let sweepFrom: CGFloat = -0.85
    private static let sweepTo: CGFloat = 1.15
    /// 高光最亮处的不透明度
    private static let highlightAlpha: CGFloat = 0.75

    private let base = CATextLayer()
    private let highlightContainer = CALayer()
    private let band = CAGradientLayer()
    private let mask = CATextLayer()
    private var animatedWidth: CGFloat = -1

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            applyText()
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for textLayer in [base, mask] {
            textLayer.truncationMode = .end
            textLayer.isWrapped = false
        }
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        highlightContainer.mask = mask
        highlightContainer.addSublayer(band)
        layer?.addSublayer(base)
        layer?.addSublayer(highlightContainer)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let size = NSAttributedString(string: text, attributes: [.font: ShimmerLabel.font]).size()
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [base, highlightContainer, mask] as [CALayer] {
            item.frame = bounds
        }
        let width = bounds.width
        band.frame = CGRect(x: width * Self.sweepFrom, y: 0, width: width * Self.bandRatio, height: bounds.height)
        CATransaction.commit()
        if width != animatedWidth {
            animatedWidth = width
            let sweep = CABasicAnimation(keyPath: "position.x")
            sweep.fromValue = width * (Self.sweepFrom + Self.bandRatio / 2)
            sweep.toValue = width * (Self.sweepTo + Self.bandRatio / 2)
            sweep.duration = Self.sweepDuration
            sweep.repeatCount = .infinity
            sweep.isRemovedOnCompletion = false
            band.add(sweep, forKey: "sweep")
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let scale = window?.backingScaleFactor ?? 2
        for item in [base, mask] { item.contentsScale = scale }
        applyText()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyText()
    }

    private func applyText() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            // CATextLayer 在渲染时才解析动态色，那时已不在当前外观上下文，会按浅色外观画成深色字；这里先解析成固定颜色
            let baseColor = NSColor(cgColor: NSColor.secondaryLabelColor.cgColor) ?? .secondaryLabelColor
            base.string = NSAttributedString(string: text, attributes: [.font: ShimmerLabel.font, .foregroundColor: baseColor])
            mask.string = NSAttributedString(string: text, attributes: [.font: ShimmerLabel.font, .foregroundColor: NSColor.black])
            let highlight = NSColor.labelColor.withAlphaComponent(Self.highlightAlpha).cgColor
            band.colors = [NSColor.clear.cgColor, highlight, NSColor.clear.cgColor]
            band.locations = [0, 0.5, 1]
        }
    }
}
