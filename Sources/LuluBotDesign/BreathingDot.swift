#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import QuartzCore
import SwiftUI

// 常驻循环动画统一用 Core Animation 实现：动画在渲染服务器里跑，不经过 SwiftUI（见 AGENTS.md 高性能渲染红线）

/// 工作中状态圆点的呼吸动画（明暗与大小同步起伏）
public struct BreathingDot {
    let color: Color
    /// 一次完整呼吸（亮 → 暗 → 亮）的时长（秒）
    let period: TimeInterval
    let minOpacity: Float
    let minScale: CGFloat
    /// 相位偏移（秒）：多个圆点错开呼吸，形成依次跳动的效果
    var phaseOffset: TimeInterval = 0

    public init(color: Color, period: TimeInterval, minOpacity: Float, minScale: CGFloat, phaseOffset: TimeInterval = 0) {
        self.color = color
        self.period = period
        self.minOpacity = minOpacity
        self.minScale = minScale
        self.phaseOffset = phaseOffset
    }
}

public extension BreathingDot {
    /// 状态圆点通用呼吸节奏：一个周期的时长（秒）
    static let standardPeriod: TimeInterval = 1.6
    /// 状态圆点通用呼吸节奏：最暗的不透明度
    static let standardMinOpacity: Float = 0.35
    /// 状态圆点通用呼吸节奏：最小缩放
    static let standardMinScale: CGFloat = 0.8

    /// 通用状态圆点呼吸（头像工作中、服务器连接中等状态指示共用同一节奏）
    static func standard(color: Color, phaseOffset: TimeInterval = 0) -> BreathingDot {
        BreathingDot(color: color, period: standardPeriod, minOpacity: standardMinOpacity, minScale: standardMinScale, phaseOffset: phaseOffset)
    }
}

#if canImport(AppKit)
extension BreathingDot: NSViewRepresentable {
    public func makeNSView(context: Context) -> BreathingDotView {
        BreathingDotView()
    }

    public func updateNSView(_ view: BreathingDotView, context: Context) {
        view.configure(color: NSColor(color), period: period, minOpacity: minOpacity, minScale: minScale, phaseOffset: phaseOffset)
    }
}

public final class BreathingDotView: NSView {
    private let dot = CALayer()
    private var color = NSColor.clear
    private var animation: CAAnimationGroup?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(dot)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(color: NSColor, period: TimeInterval, minOpacity: Float, minScale: CGFloat, phaseOffset: TimeInterval) {
        self.color = color
        applyColor()
        animation = dot.addBreathing(replacing: animation, period: period, minOpacity: minOpacity, minScale: minScale, phaseOffset: phaseOffset)
    }

    override public func layout() {
        super.layout()
        dot.fitCircle(in: bounds)
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColor()
    }

    private func applyColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            dot.backgroundColor = color.cgColor
        }
    }
}
#else
extension BreathingDot: UIViewRepresentable {
    public func makeUIView(context: Context) -> BreathingDotView {
        BreathingDotView()
    }

    public func updateUIView(_ view: BreathingDotView, context: Context) {
        view.configure(color: UIColor(color), period: period, minOpacity: minOpacity, minScale: minScale, phaseOffset: phaseOffset)
    }
}

public final class BreathingDotView: UIView {
    private let dot = CALayer()
    private var color = UIColor.clear
    private var animation: CAAnimationGroup?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layer.addSublayer(dot)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: BreathingDotView, _) in view.applyColor() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(color: UIColor, period: TimeInterval, minOpacity: Float, minScale: CGFloat, phaseOffset: TimeInterval) {
        self.color = color
        applyColor()
        animation = dot.addBreathing(replacing: animation, period: period, minOpacity: minOpacity, minScale: minScale, phaseOffset: phaseOffset)
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        dot.fitCircle(in: bounds)
    }

    private func applyColor() {
        dot.backgroundColor = color.resolvedColor(with: traitCollection).cgColor
    }
}
#endif

private extension CALayer {
    /// 半个周期由亮到暗，自动反向回到亮；周期未变时沿用已有动画
    func addBreathing(replacing existing: CAAnimationGroup?, period: TimeInterval, minOpacity: Float, minScale: CGFloat, phaseOffset: TimeInterval) -> CAAnimationGroup {
        if let existing, existing.duration == period / 2 { return existing }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 1
        opacity.toValue = minOpacity
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = minScale
        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        group.duration = period / 2
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        group.isRemovedOnCompletion = false
        group.timeOffset = phaseOffset
        add(group, forKey: "breath")
        return group
    }

    func fitCircle(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = bounds
        cornerRadius = min(bounds.width, bounds.height) / 2
        CATransaction.commit()
    }
}
