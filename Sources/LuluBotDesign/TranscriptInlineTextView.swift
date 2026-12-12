#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif
import Litext
import LuluBotCore
import SwiftUI

#if canImport(UIKit)
private typealias InlinePlatformFont = UIFont
private typealias InlinePlatformColor = UIColor
#elseif canImport(AppKit)
private typealias InlinePlatformFont = NSFont
private typealias InlinePlatformColor = NSColor
#endif

/// 用户气泡正文的原生视图（Mac 与 iOS 共用）：与回复正文同一层 Litext 文本标签，文字与 `InlinePillAttachment` 胶囊同排混排；
/// 行高显示前按 `size(for:width:)` 精确算出并缓存，与对话行高测量规则一致
@MainActor
public final class TranscriptInlineTextView: TranscriptPlatformView {
    /// 测量结果缓存上限（按内容、字号与宽度）
    private static let sizeCacheCapacity = 512
    private static var sizeCache = BoundedCache<SizeKey, CGSize>(capacity: sizeCacheCapacity)
    /// 测量未命中缓存、真正排版的次数（供测试确认缓存生效）
    static var sizeCacheMissCount = 0
    /// 气泡正文行间距（与原 SwiftUI 气泡 `.lineSpacing(3)` 一致）
    static let lineSpacing: CGFloat = 3
    /// 正文选区底色的不透明度（品牌色气泡上的白色选区）
    private static let selectionOpacity: CGFloat = 0.35

    /// 决定排版与交互的全部输入
    public struct Configuration: Equatable {
        public let segments: [MessageSegment]
        public let chatFontSize: ChatFontSize
        /// 后台预编译的文本段链接标注（原文 -> 带 `.link` 的 AttributedString），未命中时按纯文本显示
        public let attributedTexts: [String: AttributedString]
        public let reachableFilePaths: Set<String>?
        public let hasFileLocationActions: Bool

        public init(
            segments: [MessageSegment],
            chatFontSize: ChatFontSize,
            attributedTexts: [String: AttributedString] = [:],
            reachableFilePaths: Set<String>? = nil,
            hasFileLocationActions: Bool = false
        ) {
            self.segments = Self.normalized(segments)
            self.chatFontSize = chatFontSize
            self.attributedTexts = attributedTexts
            self.reachableFilePaths = reachableFilePaths
            self.hasFileLocationActions = hasFileLocationActions
        }

        /// 相邻文本段合并（与后台预编译链接标注的分段口径一致）
        public static func normalized(_ segments: [MessageSegment]) -> [MessageSegment] {
            var result: [MessageSegment] = []
            for segment in segments {
                if case .text(let text) = segment {
                    guard !text.isEmpty else { continue }
                    if case .text(let previous) = result.last {
                        result[result.count - 1] = .text(previous + text)
                        continue
                    }
                }
                result.append(segment)
            }
            return result
        }

        /// 需要后台预编译链接标注的文本段
        public static func textFragments(_ segments: [MessageSegment]) -> [String] {
            normalized(segments).compactMap {
                if case .text(let text) = $0 { return text }
                return nil
            }
        }
    }

    private struct SizeKey: Hashable {
        let segments: [MessageSegment]
        let bodyPointSize: CGFloat
        let pillPointSize: CGFloat
        let width: CGFloat
    }

    /// 字体与由它推出的胶囊几何
    private struct Fonts {
        let body: InlinePlatformFont
        let pill: InlinePlatformFont
        let ascent: CGFloat
        let descent: CGFloat
        /// 胶囊可见高度
        let pillHeight: CGFloat
        /// 胶囊比字面高出部分的一半：首末行胶囊画出文字区的距离，视图上下各留这么多
        let pillOverflow: CGFloat

        init(_ chatFontSize: ChatFontSize) {
            body = InlinePlatformFont.systemFont(ofSize: chatFontSize.bodyPointSize)
            #if canImport(UIKit)
            pill = InlinePillRenderer.pillFont(forBody: body, traitCollection: UITraitCollection.current)
            #elseif canImport(AppKit)
            pill = InlinePillRenderer.pillFont(forBody: body)
            #endif
            ascent = CTFontGetAscent(body)
            descent = CTFontGetDescent(body)
            pillHeight = InlinePillRenderer.metrics(title: "", iconSize: .zero, bodyFont: body, pillFont: pill).size.height
            pillOverflow = max(0, pillHeight - ascent - descent) / 2
        }
    }

    /// 点按 / 菜单执行的外部能力（SwiftUI 每次更新时注入）
    public var actionHandler = InlinePillActionHandler()

    private let label = TextLabelView()
    private var configuration: Configuration?
    private var verticalInset: CGFloat = 0
    #if canImport(AppKit)
    /// 文本型胶囊的原文弹窗（系统 NSPopover，锚定被点的胶囊）
    private let detailPopover = TextDetailPopoverController()
    #endif

    override public init(frame: CGRect) {
        super.init(frame: frame)
        label.isSelectable = true
        label.selectionBackgroundColor = InlinePlatformColor.white.withAlphaComponent(Self.selectionOpacity)
        label.linkHighlightColor = InlinePlatformColor.white.withAlphaComponent(Self.selectionOpacity)
        label.delegate = self
        #if canImport(UIKit)
        backgroundColor = .clear
        label.backgroundColor = .clear
        #endif
        addSubview(label)
    }

    @available(*, unavailable)
    public required init?(coder _: NSCoder) { nil }

    public func configure(_ next: Configuration) {
        guard next != configuration else { return }
        // 单元格复用换了内容：旧选区不能沿用到新消息上
        if configuration?.segments != next.segments { label.clearSelection() }
        configuration = next
        let fonts = Fonts(next.chatFontSize)
        verticalInset = Self.hasTokens(next.segments) ? fonts.pillOverflow : 0
        label.attributedText = Self.attributedText(for: next, fonts: fonts, host: self)
        setNeedsLayoutCompat()
    }

    #if canImport(AppKit)
    /// 弹出文本型胶囊原文（同一胶囊再点收起）
    func toggleDetailPopover(for token: InlineToken, from pill: TranscriptPlatformView) {
        guard let event = NSApp.currentEvent else { return }
        detailPopover.toggle(token: token, relativeTo: pill.bounds, of: pill, preferredEdge: .minY, triggeringEvent: event)
    }
    #endif

    #if canImport(UIKit)
    /// 已执行过的全选请求序号（SwiftUI 递增时才全选一次）
    var selectAllRevision = 0

    /// 从菜单进入划词：全选正文（长按手势已关闭，不与气泡长按菜单冲突）
    public func beginTextSelection() {
        label.selectAll()
    }
    #endif

    // MARK: - 测量

    /// 按最大宽度算实际占用尺寸（短文本宽度小于最大宽度，供按内容收缩的气泡使用）
    public static func size(for configuration: Configuration, width: CGFloat) -> CGSize {
        let fonts = Fonts(configuration.chatFontSize)
        let key = SizeKey(segments: configuration.segments, bodyPointSize: fonts.body.pointSize, pillPointSize: fonts.pill.pointSize, width: width)
        if let cached = sizeCache[key] { return cached }
        sizeCacheMissCount += 1
        let text = makeLayout(configuration, width: width).sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        let inset = hasTokens(configuration.segments) ? fonts.pillOverflow : 0
        let size = CGSize(width: min(width, ceil(text.width)), height: ceil(text.height + inset * 2))
        sizeCache[key] = size
        return size
    }

    /// 离屏排版（不建附件视图），供测量与测试读取行信息
    static func makeLayout(_ configuration: Configuration, width: CGFloat) -> TextLabel.Layout {
        let layout = TextLabel.Layout(attributedString: attributedText(for: configuration, fonts: Fonts(configuration.chatFontSize), host: nil))
        layout.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        return layout
    }

    private static func hasTokens(_ segments: [MessageSegment]) -> Bool {
        segments.contains { if case .token = $0 { return true } else { return false } }
    }

    // MARK: - 富文本

    /// 文字与胶囊附件拼成一段富文本；`host` 为 nil 时只占位不建视图（测量用）
    private static func attributedText(for configuration: Configuration, fonts: Fonts, host: TranscriptInlineTextView?) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let base: [NSAttributedString.Key: Any] = [
            .font: fonts.body,
            .foregroundColor: InlinePlatformColor.white,
            .paragraphStyle: paragraph
        ]
        let segments = configuration.segments
        let result = NSMutableAttributedString()
        for (index, segment) in segments.enumerated() {
            let previousIsToken = index > 0 && isToken(segments[index - 1])
            let nextIsToken = index + 1 < segments.count && isToken(segments[index + 1])
            switch segment {
            case .text(let raw):
                result.append(textPiece(raw, attributes: base, links: configuration.attributedTexts[raw], trimLeading: previousIsToken, trimTrailing: nextIsToken))
            case .token(let token):
                let metrics = InlinePillRenderer.metrics(token: token, bodyFont: fonts.body, pillFont: fonts.pill)
                var view: InlinePillView?
                if let host {
                    let previousText = result.string.last
                    let nextText: Character? = if index + 1 < segments.count, case .text(let next) = segments[index + 1] { next.first } else { nil }
                    let pill = InlinePillView(
                        token: token,
                        actions: InlinePillActions(
                            token: token,
                            reachableFilePaths: configuration.reachableFilePaths,
                            hasFileLocationActions: configuration.hasFileLocationActions
                        ),
                        pillFont: fonts.pill,
                        pillHeight: fonts.pillHeight,
                        leadingSeparator: previousText.map { !$0.isWhitespace } ?? false,
                        trailingSeparator: nextText.map { !$0.isWhitespace } ?? false
                    )
                    pill.host = host
                    view = pill
                }
                let attachment = InlinePillAttachment(token: token, metrics: metrics, bodyAscent: fonts.ascent, bodyDescent: fonts.descent, view: view)
                result.append(attachment.attributedString(attributes: base))
            }
        }
        return result
    }

    private static func isToken(_ segment: MessageSegment) -> Bool {
        if case .token = segment { return true }
        return false
    }

    /// 文本段：叠加链接标注；紧挨胶囊的一个空格去掉——间距已由胶囊外留白提供，旧消息里补过的空格不再显示成双倍间距
    private static func textPiece(
        _ raw: String,
        attributes: [NSAttributedString.Key: Any],
        links: AttributedString?,
        trimLeading: Bool,
        trimTrailing: Bool
    ) -> NSAttributedString {
        let piece = NSMutableAttributedString(string: raw, attributes: attributes)
        if let links {
            for run in links.runs {
                guard let url = run.link else { continue }
                let range = NSRange(run.range, in: links)
                guard range.location != NSNotFound, NSMaxRange(range) <= piece.length else { continue }
                piece.addAttributes([.link: url, .underlineStyle: NSUnderlineStyle.single.rawValue], range: range)
            }
        }
        if trimTrailing, piece.string.hasSuffix(" ") {
            piece.deleteCharacters(in: NSRange(location: piece.length - 1, length: 1))
        }
        if trimLeading, piece.string.hasPrefix(" ") {
            piece.deleteCharacters(in: NSRange(location: 0, length: 1))
        }
        return piece
    }

    // MARK: - 布局

    #if canImport(UIKit)
    override public func layoutSubviews() {
        super.layoutSubviews()
        layoutLabel()
    }
    #elseif canImport(AppKit)
    override public var isFlipped: Bool { true }

    override public func layout() {
        super.layout()
        layoutLabel()
    }
    #endif

    private func layoutLabel() {
        label.frame = bounds.insetBy(dx: 0, dy: verticalInset)
        label.preferredMaxLayoutWidth = bounds.width
        #if canImport(UIKit)
        // 长按留给气泡菜单，划词改由菜单「选择文本」进入
        for gesture in label.gestureRecognizers ?? [] where gesture is UILongPressGestureRecognizer {
            gesture.isEnabled = false
        }
        #endif
    }

    private func setNeedsLayoutCompat() {
        #if canImport(UIKit)
        setNeedsLayout()
        #elseif canImport(AppKit)
        needsLayout = true
        #endif
    }
}

extension TranscriptInlineTextView: TextLabelViewDelegate {
    public func textLabelView(_: TextLabelView, didTapHighlightRegion region: TextLabel.HighlightRegion, at _: CGPoint) {
        switch region.attributes[.link] {
        case let url as URL: actionHandler.openURL(url)
        case let string as String: if let url = URL(string: string) { actionHandler.openURL(url) }
        default: break
        }
    }
}

// MARK: - SwiftUI

/// 在 SwiftUI 里嵌入用户气泡原生正文：尺寸按建议宽度直接算出并缓存，短文本按实际宽度收缩
public struct NativeInlineText: View {
    let configuration: TranscriptInlineTextView.Configuration
    let onJumpToQuote: (TranscriptJumpTarget) -> Void
    /// 每次递增触发一次全选划词（iOS 气泡菜单「选择文本」）
    let selectAllRevision: Int

    @Environment(\.openURL) private var openURL
    @Environment(\.fileLocationActions) private var fileLocationActions
    #if canImport(UIKit)
    @State private var presentedDetailToken: InlineToken?
    #endif

    public init(
        segments: [MessageSegment],
        chatFontSize: ChatFontSize,
        attributedTexts: [String: AttributedString] = [:],
        reachableFilePaths: Set<String>? = nil,
        selectAllRevision: Int = 0,
        onJumpToQuote: @escaping (TranscriptJumpTarget) -> Void = { _ in }
    ) {
        // 文件位置操作只影响菜单项，在 body 里拼进配置
        configuration = .init(segments: segments, chatFontSize: chatFontSize, attributedTexts: attributedTexts, reachableFilePaths: reachableFilePaths)
        self.selectAllRevision = selectAllRevision
        self.onJumpToQuote = onJumpToQuote
    }

    public var body: some View {
        let resolved = TranscriptInlineTextView.Configuration(
            segments: configuration.segments,
            chatFontSize: configuration.chatFontSize,
            attributedTexts: configuration.attributedTexts,
            reachableFilePaths: configuration.reachableFilePaths,
            hasFileLocationActions: fileLocationActions != nil
        )
        #if canImport(UIKit)
        NativeTranscriptTextRepresentable<TranscriptInlineTextView>(configuration: resolved, fillsWidth: false) { view in
            view.configure(resolved)
            view.actionHandler = handler(showText: { token, _ in presentedDetailToken = token })
            if view.selectAllRevision != selectAllRevision {
                view.selectAllRevision = selectAllRevision
                if selectAllRevision > 0 { view.beginTextSelection() }
            }
        }
        .textDetailPopover(token: $presentedDetailToken)
        #elseif canImport(AppKit)
        NativeTranscriptTextRepresentable<TranscriptInlineTextView>(configuration: resolved, fillsWidth: false) { view in
            view.configure(resolved)
            view.actionHandler = handler(showText: { [weak view] token, pill in view?.toggleDetailPopover(for: token, from: pill) })
        }
        #endif
    }

    private func handler(showText: @escaping (InlineToken, TranscriptPlatformView) -> Void) -> InlinePillActionHandler {
        InlinePillActionHandler(
            openURL: { openURL($0) },
            jumpToQuote: onJumpToQuote,
            showText: showText,
            fileLocationActions: fileLocationActions
        )
    }
}

extension TranscriptInlineTextView: NativeTranscriptTextView {}
