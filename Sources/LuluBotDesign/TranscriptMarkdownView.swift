#if canImport(UIKit)
import UIKit
import Litext
#elseif canImport(AppKit)
import AppKit
#endif
import LuluBotClient
import LuluBotCore
import SwiftUI
// 只按类型导入：本模块自己也有名为 MarkdownView 的 SwiftUI 视图
import class MarkdownView.MarkdownContent
import class MarkdownView.MarkdownTextView
import enum MarkdownView.LinkPayload
import struct MarkdownView.MarkdownTheme

#if canImport(UIKit)
public typealias TranscriptPlatformView = UIView
typealias TranscriptPlatformColor = UIColor
private typealias TranscriptPlatformFont = UIFont
#elseif canImport(AppKit)
public typealias TranscriptPlatformView = NSView
typealias TranscriptPlatformColor = NSColor
private typealias TranscriptPlatformFont = NSFont
#endif

/// 对话里一段回复正文的原生 Markdown 视图（Mac 表格单元格与 iOS 列表单元格共用）：
/// 正文由 MarkdownView 整段排版；主动推送消息在左侧画品牌色竖条；上下留白与 `transcriptRowSpacing` 一致
@MainActor
public final class TranscriptMarkdownView: TranscriptPlatformView {
    /// 解析结果缓存上限（按原文与字号）
    private static let contentCacheCapacity = 256
    private static var contentCache = BoundedCache<String, MarkdownContent>(capacity: contentCacheCapacity)
    private static var themes: [FontMetrics: MarkdownTheme] = [:]
    /// 专用于测高的离屏视图
    private static let sizingView: MarkdownTextView = {
        let view = MarkdownTextView()
        view.defersLayoutDuringContentUpdate = true
        view.throttleInterval = nil
        return view
    }()

    /// 正文里的链接点击（链接、文件、作品地址由各端决定怎么打开）
    public var onOpenURL: (URL) -> Void = { _ in }

    #if canImport(UIKit)
    /// 是否允许长按直接划词：iOS 列表里长按要弹整条回复的菜单，正文划词改由菜单「选择文本」进入
    public var allowsLongPressSelection: Bool = true {
        didSet {
            guard allowsLongPressSelection != oldValue else { return }
            applyLongPressSelectionEnabled()
        }
    }

    /// 长按点落在标点或空白处时，向两侧就近寻找可选词的最大字符偏移
    private static let nearbyWordSearchRadius = 64

    /// 从菜单进入正文划词：只选中长按位置附近的单个词（不自动全选），由用户拖动手柄调整范围
    public func beginTextSelection(at pointInView: CGPoint? = nil) {
        let targetLabel = pointInView.flatMap { selectableLabel(at: $0, in: self) } ?? textView.textLabelView
        guard targetLabel.isSelectable else { return }
        let length = targetLabel.attributedText.length
        guard length > 0 else { return }

        let anchorIndex: Int
        if let pointInView {
            let localPoint = convert(pointInView, to: targetLabel)
            anchorIndex = min(max(targetLabel.characterIndex(at: localPoint) ?? 0, 0), length - 1)
        } else {
            anchorIndex = 0
        }

        targetLabel.clearSelection()
        if trySelectWord(near: anchorIndex, in: targetLabel, length: length) {
            return
        }
        // 整段无常规词（如纯符号/Emoji）时仅选锚点单字符，绝不全选
        let nsText = targetLabel.attributedText.string as NSString
        targetLabel.selectionRange = nsText.rangeOfComposedCharacterSequence(at: anchorIndex)
    }

    /// 查找命中点下最深层的可选文本视图（支持代码块、表格内嵌文本）
    private func selectableLabel(at pointInSelf: CGPoint, in view: UIView) -> TextLabelView? {
        for subview in view.subviews.reversed() where !subview.isHidden && subview.alpha > 0 {
            let localPoint = convert(pointInSelf, to: subview)
            guard subview.bounds.contains(localPoint) else { continue }
            if let found = selectableLabel(at: pointInSelf, in: subview) {
                return found
            }
            if let label = subview as? TextLabelView, label.isSelectable, label.attributedText.length > 0 {
                return label
            }
        }
        return nil
    }

    /// 优先选中锚点处词语；若落在空白/标点上，则向两侧就近扩散寻找可分词位置
    private func trySelectWord(near anchor: Int, in label: TextLabelView, length: Int) -> Bool {
        func tryIndex(_ index: Int) -> Bool {
            label.selectWord(at: index)
            return (label.selectionRange?.length ?? 0) > 0
        }
        if tryIndex(anchor) { return true }
        for offset in 1...Self.nearbyWordSearchRadius {
            let left = anchor - offset
            let right = anchor + offset
            if left >= 0, tryIndex(left) { return true }
            if right < length, tryIndex(right) { return true }
            if left < 0 && right >= length { break }
        }
        return false
    }

    /// 正文与代码块 / 表格等内嵌文本视图都关掉长按划词，避免抢走列表的上下文菜单手势
    private func applyLongPressSelectionEnabled() {
        setLongPressSelectionEnabled(allowsLongPressSelection, in: self)
    }

    private func setLongPressSelectionEnabled(_ enabled: Bool, in view: UIView) {
        for gesture in view.gestureRecognizers ?? [] where gesture is UILongPressGestureRecognizer {
            gesture.isEnabled = enabled
        }
        for subview in view.subviews {
            setLongPressSelectionEnabled(enabled, in: subview)
        }
    }
    #endif

    private let textView = MentionMarkdownTextView()
    private let bar = TranscriptPlatformView()
    private var configuration: Configuration?

    /// 决定排版与外观的全部输入
    public struct Configuration: Equatable {
        public let markdown: String
        let fonts: FontMetrics
        public let proactiveBar: TranscriptDisplayRow.ProactiveBarPosition?
        /// 正文块上方的外留白（仅用于让主动推送竖条跨过块间距延伸到上一行，块本体零内边距）
        public let outerTopPadding: CGFloat
        /// 正文块下方的外留白（仅用于让主动推送竖条跨过块间距延伸到下一行，块本体零内边距）
        public let outerBottomPadding: CGFloat
        /// 要高亮的「@成员名」（群聊发言）
        public let mentionNames: [String]
        /// 所属 server 的主目录（展开正文里的 `~/` 链接，按连接隔离）
        public let homeDirectory: String?

        public init(
            markdown: String,
            chatFontSize: ChatFontSize,
            proactiveBar: TranscriptDisplayRow.ProactiveBarPosition? = nil,
            outerTopPadding: CGFloat = 0,
            outerBottomPadding: CGFloat = 0,
            mentionNames: [String] = [],
            homeDirectory: String? = nil
        ) {
            self.markdown = markdown
            self.fonts = FontMetrics(chatFontSize)
            self.proactiveBar = proactiveBar
            self.outerTopPadding = outerTopPadding
            self.outerBottomPadding = outerBottomPadding
            self.mentionNames = mentionNames
            self.homeDirectory = homeDirectory
        }

        /// 正文相对左缘的缩进（主动推送让出竖条）
        var leadingIndent: CGFloat { proactiveBar == nil ? 0 : DS.Proactive.contentIndent }

        /// 竖条是否向上延伸到块外留白（非首行，使多行竖条连续无断缝）
        var barCoversTopPadding: Bool { proactiveBar == .middle || proactiveBar == .last }

        /// 竖条是否向下延伸到块外留白（非末行，使多行竖条连续无断缝）
        var barCoversBottomPadding: Bool { proactiveBar == .first || proactiveBar == .middle }
    }

    /// 实际点数（iOS 会随系统字号缩放，不能只按档位缓存）
    struct FontMetrics: Hashable {
        let body: CGFloat
        let code: CGFloat
        let h1: CGFloat
        let h2: CGFloat

        init(_ size: ChatFontSize) {
            body = size.bodyPointSize
            code = size.codePointSize
            h1 = size.headingPointSize(level: 1)
            h2 = size.headingPointSize(level: 2)
        }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        textView.defersLayoutDuringContentUpdate = true
        textView.throttleInterval = nil
        textView.linkHandler = { [weak self] payload, _, _ in
            let homeDirectory = self?.configuration?.homeDirectory
            let resolved: URL? = switch payload {
            case .url(let url): Self.resolvedLinkURL(for: url, homeDirectory: homeDirectory)
            case .string(let string): Self.resolvedLinkURL(for: string, configuration: self?.configuration)
            }
            if let resolved { self?.onOpenURL(resolved) }
        }
        #if canImport(AppKit) && !canImport(UIKit)
        bar.wantsLayer = true
        #endif
        addSubview(bar)
        addSubview(textView)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    public func configure(_ next: Configuration) {
        guard next != configuration else { return }
        let previous = configuration
        configuration = next
        let contentChanged = previous?.markdown != next.markdown || previous?.fonts != next.fonts
        let mentionsChanged = previous?.mentionNames != next.mentionNames
        textView.mentionNames = next.mentionNames
        if contentChanged {
            textView.setContentImmediately(Self.content(for: next), theme: Self.theme(next.fonts))
        } else if mentionsChanged {
            textView.invalidateInlineDecoration()
        }
        bar.isHidden = next.proactiveBar == nil
        applyBarStyle()
        setNeedsLayoutCompat()
    }

    /// 按宽度算整行高度（含行底留白）
    public static func height(for configuration: Configuration, width: CGFloat) -> CGFloat {
        size(for: configuration, width: width).height
    }

    /// 按最大宽度算实际占用尺寸（短文本宽度小于最大宽度，供按内容收缩的气泡使用）
    public static func size(for configuration: Configuration, width: CGFloat) -> CGSize {
        let textWidth = max(1, width - configuration.leadingIndent)
        sizingView.setContentImmediately(content(for: configuration), theme: theme(configuration.fonts))
        let text = sizingView.boundingSize(for: textWidth)
        return CGSize(
            width: min(width, ceil(text.width) + configuration.leadingIndent),
            height: ceil(text.height)
        )
    }

    #if canImport(UIKit)
    public override func layoutSubviews() {
        super.layoutSubviews()
        layoutContent()
    }

    public override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        applyBarStyle()
    }
    #elseif canImport(AppKit)
    public override var isFlipped: Bool { true }

    public override func layout() {
        super.layout()
        layoutContent()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyBarStyle()
    }
    #endif

    private func layoutContent() {
        guard let configuration else { return }
        let indent = configuration.leadingIndent
        let textWidth = max(1, bounds.width - indent)
        textView.frame = CGRect(x: indent, y: 0, width: textWidth, height: bounds.height)
        let extendTop = configuration.barCoversTopPadding ? configuration.outerTopPadding : 0
        let extendBottom = configuration.barCoversBottomPadding ? configuration.outerBottomPadding : 0
        bar.frame = CGRect(x: 0, y: -extendTop, width: DS.Proactive.barWidth, height: bounds.height + extendTop + extendBottom)
        #if canImport(UIKit)
        // 内嵌代码块 / 表格的文本视图在排版时才建出来，关掉长按后每次排版都要补一次
        if !allowsLongPressSelection {
            applyLongPressSelectionEnabled()
        }
        #endif
    }

    /// 竖条颜色与端帽：首尾行圆角收口，中间行直边连续
    private func applyBarStyle() {
        guard let position = configuration?.proactiveBar else { return }
        let color = TranscriptPlatformColor(DS.Proactive.barColor)
        #if canImport(UIKit)
        bar.backgroundColor = color
        let layer = bar.layer
        #elseif canImport(AppKit)
        guard let layer = bar.layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance { layer.backgroundColor = color.cgColor }
        #endif
        layer.cornerRadius = DS.Proactive.barCornerRadius
        // 翻转坐标下 MinY 是顶部
        var corners: CACornerMask = []
        if position == .first || position == .single { corners.formUnion([.layerMinXMinYCorner, .layerMaxXMinYCorner]) }
        if position == .last || position == .single { corners.formUnion([.layerMinXMaxYCorner, .layerMaxXMaxYCorner]) }
        layer.maskedCorners = corners
    }

    private func setNeedsLayoutCompat() {
        #if canImport(UIKit)
        setNeedsLayout()
        #elseif canImport(AppKit)
        needsLayout = true
        #endif
    }

    /// 规范化正文字符串链接目标：支持 file://、~/...（按远程 server 主目录展开）、/绝对路径、中文路径及行号后缀
    nonisolated static func resolvedLinkURL(
        for destination: String,
        homeDirectory: String? = nil
    ) -> URL? {
        TextEntityDetector.normalizeLinkDestination(destination, homeDirectory: homeDirectory)
    }

    /// 按当前视图配置（含所属 server 的主目录）规范化正文链接目标
    nonisolated static func resolvedLinkURL(
        for destination: String,
        configuration: Configuration?
    ) -> URL? {
        resolvedLinkURL(for: destination, homeDirectory: configuration?.homeDirectory)
    }

    /// 规范化正文 URL 链接目标：file:// 剥离行号后缀与冗余路径，其余原样返回
    nonisolated static func resolvedLinkURL(
        for url: URL,
        homeDirectory: String? = nil
    ) -> URL {
        guard url.isFileURL else { return url }
        return TextEntityDetector.normalizeLinkDestination(url.absoluteString, homeDirectory: homeDirectory) ?? url
    }

    private static func content(for configuration: Configuration) -> MarkdownContent {
        let key = "\(configuration.fonts.body)|\(configuration.markdown)"
        if let cached = contentCache[key] { return cached }
        let content = MarkdownContent(markdown: configuration.markdown, theme: theme(configuration.fonts))
        contentCache[key] = content
        return content
    }

    /// 与 SwiftUI 正文一致的字号、行内代码字号、段间距与品牌色链接
    private static func theme(_ fonts: FontMetrics) -> MarkdownTheme {
        if let cached = themes[fonts] { return cached }
        var theme = MarkdownTheme()
        theme.fonts.body = .systemFont(ofSize: fonts.body)
        theme.fonts.bold = .systemFont(ofSize: fonts.body, weight: .semibold)
        theme.fonts.italic = italicFont(ofSize: fonts.body)
        theme.fonts.codeInline = .monospacedSystemFont(ofSize: fonts.code, weight: .regular)
        theme.fonts.code = .monospacedSystemFont(ofSize: fonts.code, weight: .regular)
        theme.fonts.largeTitle = .systemFont(ofSize: fonts.h1, weight: .bold)
        theme.fonts.title = .systemFont(ofSize: fonts.h2, weight: .semibold)
        let accent = TranscriptPlatformColor(BrandTheme.accent)
        theme.colors.highlight = accent
        theme.colors.emphasis = accent
        theme.colors.codeBackground = inlineCodeBackground
        theme.spacings.paragraph = MarkdownView.blockSpacing
        theme.spacings.final = 0
        themes[fonts] = theme
        return theme
    }

    /// 行内代码底色减淡的比例（与原 SwiftUI 渲染一致：系统四级标签色再减半）
    private static let inlineCodeBackgroundFactor: CGFloat = 0.5

    /// 行内代码底色：随浅色 / 深色外观变化
    private static var inlineCodeBackground: TranscriptPlatformColor {
        #if canImport(UIKit)
        UIColor { traits in
            let base = UIColor.quaternaryLabel.resolvedColor(with: traits)
            return base.withAlphaComponent(base.cgColor.alpha * inlineCodeBackgroundFactor)
        }
        #elseif canImport(AppKit)
        NSColor(name: nil) { appearance in
            var base = NSColor.quaternaryLabelColor
            appearance.performAsCurrentDrawingAppearance { base = NSColor.quaternaryLabelColor.usingColorSpace(.sRGB) ?? base }
            return base.withAlphaComponent(base.alphaComponent * inlineCodeBackgroundFactor)
        }
        #endif
    }

    private static func italicFont(ofSize size: CGFloat) -> TranscriptPlatformFont {
        let base = TranscriptPlatformFont.systemFont(ofSize: size)
        #if canImport(UIKit)
        return base.fontDescriptor.withSymbolicTraits(.traitItalic).map { UIFont(descriptor: $0, size: size) } ?? base
        #elseif canImport(AppKit)
        return NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(.italic), size: size) ?? base
        #endif
    }
}

/// 正文文本视图：给群聊发言里的「@成员名」上色（库专为提及留的正文装饰入口，代码片段不会交给它）
private final class MentionMarkdownTextView: MarkdownTextView {
    var mentionNames: [String] = []

    // 装饰只加颜色、与视图无关，按成员名跨视图复用渲染缓存
    override var inlineDecorationCacheKey: AnyHashable? { mentionNames }

    override func decorate(inlineText text: NSAttributedString, theme _: MarkdownTheme) -> NSAttributedString {
        MentionHighlight.decorate(text, names: mentionNames)
    }
}
