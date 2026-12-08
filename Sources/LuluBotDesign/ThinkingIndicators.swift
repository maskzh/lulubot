#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import LuluBotCore
import Observation
import QuartzCore
import SwiftUI

/// 会话前台可见性闸门：每个已挂载会话持有一份稳定引用，
/// 仅由耗时计时器与扫光动画等需要持续驱动的叶子视图订阅；
/// 切换会话时只翻转该布尔值，避免触发整棵 `ChatTranscriptView` 重算，同时让后台隐藏会话停止 1Hz 计时与 CA 扫光合成。
@MainActor
@Observable
public final class ConversationActivityGate {
    /// 当前会话是否处于前台可见状态
    public var isActive: Bool

    public init(isActive: Bool = true) {
        self.isActive = isActive
    }
}

extension EnvironmentValues {
    /// 当前对话流是否在前台可见（nil 视为始终可见，如独立窗口与 iOS 单页推入场景）
    @Entry public var conversationActivityGate: ConversationActivityGate? = nil
}

// 思考态指示：扫光状态文字、进度胶囊与耗时（Mac 与 iOS 共用）。扫光由 Core Animation 驱动，避免整窗逐帧更新

extension BotRuntimeStatus {
    /// 思考态文案：Agent 上报的说明 → 前台子命令 → 「思考中」
    /// 思考态一行的文案：等用户处理时为「等待你确认」，否则为思考中的动作
    public func thinkingLabel(agentName: String?, isWaitingForUser: Bool) -> String {
        isWaitingForUser ? L("等待你确认", "Waiting for you") : thinkingLabel(agentName: agentName)
    }

    public func thinkingLabel(agentName: String?) -> String {
        switch state {
        case .working:
            if let msg = message?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                return Self.humanizedStatusMessage(msg)
            }
            if let foregroundCommand {
                return L("运行 \(foregroundCommand)", "Running \(foregroundCommand)")
            }
            return L("思考中", "Thinking")
        case .offline:
            return L("启动 \(agentName ?? "Agent")", "Starting \(agentName ?? "Agent")")
        case .running:
            if let foregroundCommand {
                return L("运行 \(foregroundCommand)", "Running \(foregroundCommand)")
            }
            return L("思考中", "Thinking")
        case .idle, .blocked:
            return L("思考中", "Thinking")
        }
    }

    /// 隐藏内部 inbox/context.json 路径实现细节，仅针对读上下文替换为自然提示
    private static func humanizedStatusMessage(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("inbox/") && lower.contains("context.json") {
            return L("读取上下文", "Reading context")
        }
        return raw
    }
}

/// 思考态一行：扫光状态文字（等待用户时为橙色）+ 可选进度 + 耗时，固定 24pt 高度零抖动
public struct ThinkingStatusLine: View {
    let label: String
    let isWaitingForUser: Bool
    let progress: Int?
    let startedAt: Date

    public init(label: String, isWaitingForUser: Bool, progress: Int?, startedAt: Date) {
        self.label = label
        self.isWaitingForUser = isWaitingForUser
        self.progress = progress
        self.startedAt = startedAt
    }


    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.md) {
            if isWaitingForUser {
                Text(label)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            } else {
                ShimmeringStatusText(text: label)
            }
            if let progress, !isWaitingForUser {
                MiniProgressPill(progress: progress)
            }
            ElapsedTimerBadge(since: startedAt)
        }
        .frame(minHeight: DS.Layout.indicatorRowHeight, alignment: .leading)
    }
}

/// 极简扫光状态文字（深浅色自适应单色高光，完整尊重「减弱动态效果」）
private struct ShimmeringStatusText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.conversationActivityGate) private var activityGate
    #if !canImport(AppKit)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    var body: some View {
        let isActive = activityGate?.isActive ?? true
        if reduceMotion {
            Text(text)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        } else {
            // 平台视图没有文字基线，按当前解析字体的下沉量对齐到同行文字基线
            #if canImport(AppKit)
            let descender = ShimmerLabel.font.descender
            #else
            let descender = ShimmerLabel.font(for: dynamicTypeSize).descender
            #endif
            ShimmerLabel(text: text, isAnimating: isActive)
                .alignmentGuide(.firstTextBaseline) { $0.height + descender }
        }
    }
}

/// 极简进度胶囊（仅在 Agent 通过 OSC 7501 主动上报 progress 0..100 时出现）
public struct MiniProgressPill: View {
    let progress: Int

    public init(progress: Int) {
        self.progress = progress
    }


    public var body: some View {
        HStack(spacing: DS.Spacing.xs) {
            ProgressView(value: Double(progress), total: 100)
                .progressViewStyle(.linear)
                .frame(width: DS.Layout.progressBarWidth)
                .tint(BrandTheme.accent)
            Text("\(progress)%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

/// 独立 1 秒周期耗时计数（超过 3 秒后淡入，等宽数字零水平抖动）
public struct ElapsedTimerBadge: View {
    let since: Date
    @Environment(\.conversationActivityGate) private var activityGate

    public init(since: Date) {
        self.since = since
    }

    /// 超过该秒数才显示耗时
    private static let minimumSeconds = 3

    public var body: some View {
        // 隐藏保活会话暂停 1Hz TimelineView，避免后台每秒唤醒主线程触发布局重算
        if activityGate?.isActive ?? true {
            TimelineView(.periodic(from: since, by: 1)) { context in
                let seconds = max(0, Int(context.date.timeIntervalSince(since)))
                if seconds >= Self.minimumSeconds {
                    ElapsedLabel(seconds: seconds)
                }
            }
        }
    }
}

public struct ElapsedLabel: View {
    let seconds: Int

    public init(seconds: Int) {
        self.seconds = seconds
    }

    public var body: some View {
        Text(formatted)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(.tertiary)
    }

    private var formatted: String {
        if seconds < 60 { return "\(seconds)s" }
        return "\(seconds / 60)m \(String(format: "%02d", seconds % 60))s"
    }
}

// MARK: - 扫光文字

#if canImport(AppKit)
typealias PlatformFont = NSFont
private typealias PlatformColor = NSColor
#else
typealias PlatformFont = UIFont
private typealias PlatformColor = UIColor
#endif

/// 扫光状态文字：底字为次要色，一道高光从左向右循环扫过字形
public struct ShimmerLabel {
    let text: String
    /// 是否运行扫光动画（隐藏保活会话置为 false 以停止 Core Animation 后台合成）
    let isAnimating: Bool

    public init(text: String, isAnimating: Bool = true) {
        self.text = text
        self.isAnimating = isAnimating
    }

    /// 与 SwiftUI 的 .callout.weight(.medium) 一致
    #if canImport(AppKit)
    public static var font: NSFont {
        NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .callout).pointSize, weight: .medium)
    }
    #else
    public static var font: UIFont {
        font(for: nil)
    }

    /// 按 SwiftUI 环境中的动态字号（含 OneStepSmallerType 下调）解析对应 .callout 字号
    public static func font(for dynamicTypeSize: DynamicTypeSize?) -> UIFont {
        let pointSize: CGFloat
        if let dynamicTypeSize {
            let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
            pointSize = UIFont.preferredFont(forTextStyle: .callout, compatibleWith: traits).pointSize
        } else {
            pointSize = UIFont.preferredFont(forTextStyle: .callout).pointSize
        }
        return UIFont.systemFont(ofSize: pointSize, weight: .medium)
    }
    #endif

    /// 计算单行扫光文字在给定宽度约束下的目标尺寸（直接依据最新文本与字体，不依赖平台视图旧缓存）
    @MainActor
    static func fittedSize(for text: String, font: PlatformFont, proposedWidth: CGFloat?) -> CGSize {
        let intrinsic = ShimmerLayers.size(of: text, font: font)
        return CGSize(width: min(proposedWidth ?? intrinsic.width, intrinsic.width), height: intrinsic.height)
    }
}

/// 扫光的图层组合（两端视图共用）
@MainActor
final class ShimmerLayers {
    /// 扫一遍的时长（秒）
    private static let sweepDuration: CFTimeInterval = 1.5
    /// 高光带宽度占文字宽度的比例
    private static let bandRatio: CGFloat = 0.65
    /// 高光起点、终点（占文字宽度的比例，高光带左缘）
    private static let sweepFrom: CGFloat = -0.85
    private static let sweepTo: CGFloat = 1.15
    /// 高光最亮处的不透明度
    static let highlightAlpha: CGFloat = 0.75

    let base = CATextLayer()
    private let highlightContainer = CALayer()
    private let band = CAGradientLayer()
    let mask = CATextLayer()
    private var animatedWidth: CGFloat = -1
    private var isAnimating = true

    init(in root: CALayer) {
        for textLayer in [base, mask] {
            textLayer.truncationMode = .end
            textLayer.isWrapped = false
        }
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        highlightContainer.mask = mask
        highlightContainer.addSublayer(band)
        root.addSublayer(base)
        root.addSublayer(highlightContainer)
    }

    static func size(of text: String, font: PlatformFont = ShimmerLabel.font) -> CGSize {
        let size = NSAttributedString(string: text, attributes: [.font: font]).size()
        return CGSize(width: ceil(size.width), height: ceil(size.height))
    }

    func setAnimating(_ animating: Bool, in bounds: CGRect) {
        guard isAnimating != animating else { return }
        isAnimating = animating
        if animating {
            animatedWidth = -1
            highlightContainer.isHidden = false
            layout(in: bounds)
        } else {
            band.removeAnimation(forKey: "sweep")
            highlightContainer.isHidden = true
            animatedWidth = -1
        }
    }

    func layout(in bounds: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [base, highlightContainer, mask] as [CALayer] {
            item.frame = bounds
        }
        let width = bounds.width
        band.frame = CGRect(x: width * Self.sweepFrom, y: 0, width: width * Self.bandRatio, height: bounds.height)
        CATransaction.commit()
        guard isAnimating else { return }
        guard width != animatedWidth else { return }
        animatedWidth = width
        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = width * (Self.sweepFrom + Self.bandRatio / 2)
        sweep.toValue = width * (Self.sweepTo + Self.bandRatio / 2)
        sweep.duration = Self.sweepDuration
        sweep.repeatCount = .infinity
        sweep.isRemovedOnCompletion = false
        band.add(sweep, forKey: "sweep")
    }

    /// 颜色须由调用方在当前外观下解析成固定值：CATextLayer 渲染时才取色，那时已不在外观上下文；
    /// 同时显式同步 font、fontSize 与 foregroundColor，防止 truncationMode = .end 使用默认 36pt 白字构造省略号导致基线下沉被横切或省略号隐身
    fileprivate func apply(text: String, font: PlatformFont, baseColor: PlatformColor, highlight: CGColor) {
        for textLayer in [base, mask] {
            textLayer.font = font
            textLayer.fontSize = font.pointSize
        }
        base.foregroundColor = baseColor.cgColor
        mask.foregroundColor = PlatformColor.black.cgColor
        base.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: baseColor])
        mask.string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: PlatformColor.black])
        band.colors = [PlatformColor.clear.cgColor, highlight, PlatformColor.clear.cgColor]
        band.locations = [0, 0.5, 1]
    }

    func setScale(_ scale: CGFloat) {
        for item in [base, mask] { item.contentsScale = scale }
    }
}

#if canImport(AppKit)
extension ShimmerLabel: NSViewRepresentable {
    public func makeNSView(context: Context) -> ShimmerLabelView {
        ShimmerLabelView()
    }

    public func updateNSView(_ view: ShimmerLabelView, context: Context) {
        view.text = text
        view.isAnimating = isAnimating
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsView: ShimmerLabelView, context: Context) -> CGSize? {
        Self.fittedSize(for: text, font: Self.font, proposedWidth: proposal.width)
    }
}

public final class ShimmerLabelView: NSView {
    private(set) var layers: ShimmerLayers!

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            applyText()
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
    }

    var isAnimating = true {
        didSet {
            guard isAnimating != oldValue else { return }
            layers.setAnimating(isAnimating, in: bounds)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layers = ShimmerLayers(in: layer!)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override public var intrinsicContentSize: NSSize { ShimmerLayers.size(of: text, font: ShimmerLabel.font) }

    override public func layout() {
        super.layout()
        layers.layout(in: bounds)
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        layers.setScale(window?.backingScaleFactor ?? 2)
        applyText()
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyText()
    }

    private func applyText() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let baseColor = NSColor(cgColor: NSColor.secondaryLabelColor.cgColor) ?? .secondaryLabelColor
            let highlight = NSColor.labelColor.withAlphaComponent(ShimmerLayers.highlightAlpha).cgColor
            layers.apply(text: text, font: ShimmerLabel.font, baseColor: baseColor, highlight: highlight)
        }
    }
}
#else
extension ShimmerLabel: UIViewRepresentable {
    public func makeUIView(context: Context) -> ShimmerLabelView {
        ShimmerLabelView()
    }

    public func updateUIView(_ view: ShimmerLabelView, context: Context) {
        view.update(text: text, font: Self.font(for: context.environment.dynamicTypeSize), isAnimating: isAnimating)
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, uiView: ShimmerLabelView, context: Context) -> CGSize? {
        Self.fittedSize(for: text, font: Self.font(for: context.environment.dynamicTypeSize), proposedWidth: proposal.width)
    }
}

public final class ShimmerLabelView: UIView {
    private(set) var layers: ShimmerLayers!
    private var text = ""
    private var font: UIFont = ShimmerLabel.font
    private var isAnimating = true

    func update(text nextText: String, font nextFont: UIFont, isAnimating nextAnimating: Bool = true) {
        if isAnimating != nextAnimating {
            isAnimating = nextAnimating
            layers.setAnimating(nextAnimating, in: bounds)
        }
        guard nextText != text || nextFont != font else { return }
        text = nextText
        font = nextFont
        applyText()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        layers = ShimmerLayers(in: layer)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (view: ShimmerLabelView, _) in
            view.layers.setScale(view.traitCollection.displayScale)
            view.applyText()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override public var intrinsicContentSize: CGSize { ShimmerLayers.size(of: text, font: font) }

    override public func layoutSubviews() {
        super.layoutSubviews()
        layers.layout(in: bounds)
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        layers.setScale(traitCollection.displayScale)
        applyText()
    }

    private func applyText() {
        let baseColor = UIColor.secondaryLabel.resolvedColor(with: traitCollection)
        let highlight = UIColor.label.resolvedColor(with: traitCollection).withAlphaComponent(ShimmerLayers.highlightAlpha).cgColor
        layers.apply(text: text, font: font, baseColor: baseColor, highlight: highlight)
    }
}
#endif
