#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import LuluBotCore
import SwiftUI

/// Markdown 富文本渲染：块级结构来自 MarkdownDocument，行内样式交给 SwiftUI Text
public struct MarkdownView: View, Equatable {
    let blocks: [MarkdownBlock]
    let imagePixelSizes: [String: CGSize]
    var chatFontSize: ChatFontSize = .medium

    /// 块与块之间的垂直间距
    public static let blockSpacing: CGFloat = DS.Spacing.lg

    public init(_ markdown: String, imagePixelSizes: [String: CGSize] = [:], chatFontSize: ChatFontSize = .medium) {
        blocks = MarkdownCache.blocks(for: markdown, codePointSize: chatFontSize.codePointSize)
        self.imagePixelSizes = imagePixelSizes
        self.chatFontSize = chatFontSize
    }

    public init(blocks: [MarkdownBlock], imagePixelSizes: [String: CGSize] = [:], chatFontSize: ChatFontSize = .medium) {
        self.blocks = blocks
        self.imagePixelSizes = imagePixelSizes
        self.chatFontSize = chatFontSize
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Self.blockSpacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
    }
}

/// 解析结果缓存（同时预渲染行内代码样式，避免每次滚动/悬停重复遍历 AttributedString runs）
@MainActor
public enum MarkdownCache {
    /// 最多缓存的文档数（覆盖多个 Bot 历史回复与过程说明）
    private static let capacity = 512
    private static var storage = BoundedCache<String, [MarkdownBlock]>(capacity: capacity)

    public static func cachedBlocks(for markdown: String) -> [MarkdownBlock]? {
        storage[markdown]
    }

    public static func store(_ blocks: [MarkdownBlock], for markdown: String) {
        storage[markdown] = blocks
    }

    public static func invalidateAll() {
        storage = BoundedCache<String, [MarkdownBlock]>(capacity: capacity)
    }

    public static func blocks(for markdown: String, codePointSize: CGFloat = ChatFontSize.medium.codePointSize) -> [MarkdownBlock] {
        if let cached = storage[markdown] { return cached }
        let parsed = parseAndStyle(markdown, codePointSize: codePointSize)
        storage[markdown] = parsed
        return parsed
    }

    /// 后台线程可直接调用的纯解析 + 预着色函数
    public nonisolated static func parseAndStyle(_ markdown: String, codePointSize: CGFloat = ChatFontSize.medium.codePointSize) -> [MarkdownBlock] {
        MarkdownDocument.parse(markdown).map { prestyle($0, codePointSize: codePointSize) }
    }

    nonisolated private static func prestyle(_ block: MarkdownBlock, codePointSize: CGFloat) -> MarkdownBlock {
        switch block {
        case .paragraph(let text):
            return .paragraph(styledInline(text, codePointSize: codePointSize))
        case .heading(let level, let text):
            return .heading(level: level, styledInline(text, codePointSize: codePointSize))
        case .blockQuote(let children):
            return .blockQuote(children.map { prestyle($0, codePointSize: codePointSize) })
        case .list(let ordered, let start, let items):
            return .list(ordered: ordered, start: start, items: items.map { item in
                MarkdownListItem(checkbox: item.checkbox, blocks: item.blocks.map { prestyle($0, codePointSize: codePointSize) })
            })
        case .table(let alignments, let header, let rows):
            return .table(
                alignments: alignments,
                header: header.map { styledInline($0, codePointSize: codePointSize) },
                rows: rows.map { $0.map { styledInline($0, codePointSize: codePointSize) } }
            )
        case .codeBlock, .thematicBreak, .image:
            return block
        }
    }
}

public struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let imagePixelSizes: [String: CGSize]
    var chatFontSize: ChatFontSize = .medium

    public init(block: MarkdownBlock, imagePixelSizes: [String: CGSize], chatFontSize: ChatFontSize = .medium) {
        self.block = block
        self.imagePixelSizes = imagePixelSizes
        self.chatFontSize = chatFontSize
    }

    /// 正文行距
    private static let lineSpacing: CGFloat = DS.Typography.lineSpacing

    public var body: some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .font(.system(size: chatFontSize.bodyPointSize))
                .lineSpacing(Self.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            Text(text)
                .font(.system(size: chatFontSize.headingPointSize(level: level), weight: .semibold))
                .padding(.top, level <= 2 ? DS.Spacing.sm : DS.Spacing.xxs)
                .fixedSize(horizontal: false, vertical: true)
        case .image(let alt, let url):
            MarkdownImageRendering.view(alt: alt, url: url, pixelSize: imagePixelSizes[url.path])
        case .codeBlock(let language, let code):
            CodeBlockView(language: language, code: code, chatFontSize: chatFontSize)
        case .blockQuote(let children):
            HStack(alignment: .top, spacing: DS.Spacing.lg) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(.tertiary)
                    .frame(width: DS.Layout.quoteBarWidth)
                VStack(alignment: .leading, spacing: MarkdownView.blockSpacing) {
                    ForEach(Array(children.enumerated()), id: \.offset) { _, child in
                        MarkdownBlockView(block: child, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                    }
                }
                .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            ListBlockView(ordered: ordered, start: start, items: items, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
        case .table(let alignments, let header, let rows):
            TableBlockView(alignments: alignments, header: header, rows: rows, chatFontSize: chatFontSize)
        case .thematicBreak:
            Divider()
                .padding(.vertical, DS.Spacing.xs)
        }
    }
}

/// 行内代码：等宽字体 + 浅色底，其余样式由 SwiftUI 按 inlinePresentationIntent 渲染
public nonisolated func styledInline(_ text: AttributedString, codePointSize: CGFloat = ChatFontSize.medium.codePointSize) -> AttributedString {
    var result = text
    for run in result.runs where run.inlinePresentationIntent?.contains(.code) == true {
        result[run.range].font = .system(size: codePointSize, design: .monospaced)
        result[run.range].backgroundColor = inlineCodeBackground.opacity(0.5)
    }
    return result
}

/// 行内代码底色（系统四级标签色）
private nonisolated let inlineCodeBackground: Color = {
    #if canImport(AppKit)
    Color(nsColor: .quaternaryLabelColor)
    #else
    Color(uiColor: .quaternaryLabel)
    #endif
}()

/// Markdown 里的图片：各端按自己的方式加载（Mac 读本机 / 远程文件），App 启动时注册；未注册时显示替代文字
@MainActor
public enum MarkdownImageRendering {
    public static var render: ((_ alt: String, _ url: URL, _ pixelSize: CGSize?) -> AnyView)?

    static func view(alt: String, url: URL, pixelSize: CGSize?) -> AnyView {
        render?(alt, url, pixelSize) ?? AnyView(
            Label(alt.isEmpty ? url.lastPathComponent : alt, systemImage: "photo")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        )
    }
}

/// 复制文本到系统剪贴板
@MainActor
public func copyToPasteboard(_ text: String) {
    #if canImport(AppKit)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #else
    UIPasteboard.general.string = text
    #endif
}

// MARK: - 列表

private struct ListBlockView: View {
    let ordered: Bool
    let start: Int
    let items: [MarkdownListItem]
    let imagePixelSizes: [String: CGSize]
    let chatFontSize: ChatFontSize

    /// 列表项之间的间距
    private static let itemSpacing: CGFloat = DS.Spacing.xs

    var body: some View {
        VStack(alignment: .leading, spacing: Self.itemSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: DS.Spacing.sm) {
                    marker(index: index, item: item)
                        .font(.system(size: chatFontSize.bodyPointSize))
                    VStack(alignment: .leading, spacing: Self.itemSpacing) {
                        ForEach(Array(item.blocks.enumerated()), id: \.offset) { _, block in
                            MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func marker(index: Int, item: MarkdownListItem) -> some View {
        if let checked = item.checkbox {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary))
                .frame(width: DS.Layout.bulletMarkerWidth + DS.Spacing.xs, alignment: .leading)
        } else if ordered {
            Text("\(start + index).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: DS.Layout.orderedMarkerWidth, alignment: .trailing)
        } else {
            Text("•")
                .foregroundStyle(.secondary)
                .frame(width: DS.Layout.bulletMarkerWidth, alignment: .center)
        }
    }
}

// MARK: - 代码块

private struct CodeBlockView: View {
    let language: String?
    let code: String
    let chatFontSize: ChatFontSize

    @State private var copied = false
    @State private var isHovering = false

    /// 代码块圆角
    private static let cornerRadius: CGFloat = DS.Radius.sm
    /// 「已复制」提示持续时间
    private static let copiedFeedbackDuration: Duration = .seconds(1.5)
    /// 复制按钮是否悬停才出现（触屏没有悬停，常显）
    #if os(macOS)
    private static let revealsCopyOnHover = true
    #else
    private static let revealsCopyOnHover = false
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? L("代码", "Code"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyToPasteboard(code)
                    copied = true
                    Task {
                        try? await Task.sleep(for: Self.copiedFeedbackDuration)
                        copied = false
                    }
                } label: {
                    HStack(spacing: DS.Spacing.xs) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        Text(copied ? L("已复制", "Copied") : L("复制", "Copy"))
                    }
                    .font(.caption)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverTextButton()
                .opacity(isHovering || copied || !Self.revealsCopyOnHover ? 1 : 0)
            }
            .padding(.horizontal, DS.Spacing.lg)
            .frame(height: DS.Layout.codeHeaderHeight)

            Divider()

            HorizontalPassthroughScrollView(cacheKey: CodeBlockCacheKey(code: code, chatFontSize: chatFontSize)) {
                Text(code)
                    .font(.system(size: chatFontSize.codePointSize, design: .monospaced))
                    .lineSpacing(DS.Typography.codeLineSpacing)
                    .fixedSize()
                    .padding(.horizontal, DS.Spacing.lg)
                    .padding(.vertical, DS.Spacing.md)
            }
        }
        .background(DS.Surface.blockFill, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.separator)
        }
        .onHover { isHovering = $0 }
    }
}

/// 代码块横向滚动容器的内容缓存键（内容与字号未变时复用既有拟合尺寸，零重复同步排版）
private struct CodeBlockCacheKey: Equatable {
    let code: String
    let chatFontSize: ChatFontSize
}

#if os(macOS)
/// 仅消费横向滚轮的轻量水平滚动容器：SwiftUI List 内嵌 ScrollView(.horizontal) 在 macOS 上会截断纵向滚轮，
/// 此容器在内容未超宽或主导方向为纵向时直接把滚轮事件透传给外层 List，鼠标停在表格/代码块上也可顺滑纵向滚动；
/// 通过 `cacheKey` 缓存拟合尺寸，避免 `updateNSView` / `sizeThatFits` / `layout()` 反复同步触发 `NSHostingController.sizeThatFits`。
struct HorizontalPassthroughScrollView<CacheKey: Equatable, Content: View>: NSViewRepresentable {
    let cacheKey: CacheKey
    /// 是否紧贴内容自然宽度（窄表格为 true，代码块为 false 撑满容器）
    var hugsContentWidth: Bool = false
    let content: Content

    init(cacheKey: CacheKey, hugsContentWidth: Bool = false, @ViewBuilder content: () -> Content) {
        self.cacheKey = cacheKey
        self.hugsContentWidth = hugsContentWidth
        self.content = content()
    }

    func makeNSView(context: Context) -> PassthroughHorizontalNSScrollView<CacheKey, Content> {
        PassthroughHorizontalNSScrollView(rootView: content, cacheKey: cacheKey)
    }

    func updateNSView(_ scrollView: PassthroughHorizontalNSScrollView<CacheKey, Content>, context: Context) {
        scrollView.update(rootView: content, cacheKey: cacheKey)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassthroughHorizontalNSScrollView<CacheKey, Content>, context: Context) -> CGSize? {
        let fitting = nsView.contentFittingSize()
        let naturalWidth = ceil(fitting.width)
        let width: CGFloat
        if hugsContentWidth {
            width = min(proposal.width ?? naturalWidth, naturalWidth)
        } else {
            width = proposal.width ?? naturalWidth
        }
        return CGSize(width: max(1, width), height: max(1, ceil(fitting.height)))
    }
}

final class PassthroughHorizontalNSScrollView<CacheKey: Equatable, Content: View>: NSScrollView {
    private let hostingController: NSHostingController<AnyView>
    private var lastCacheKey: CacheKey
    private var cachedFittingSize: CGSize?

    init(rootView: Content, cacheKey: CacheKey) {
        let controller = NSHostingController(rootView: AnyView(rootView.fixedSize()))
        controller.sizingOptions = []
        self.hostingController = controller
        self.lastCacheKey = cacheKey
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        contentView.drawsBackground = false
        documentView = controller.view
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func update(rootView: Content, cacheKey: CacheKey) {
        if lastCacheKey != cacheKey {
            lastCacheKey = cacheKey
            cachedFittingSize = nil
            hostingController.rootView = AnyView(rootView.fixedSize())
        }
        if cachedFittingSize == nil {
            syncDocumentSize()
        }
    }

    func contentFittingSize() -> CGSize {
        if let cachedFittingSize {
            syncDocumentSize(knownFit: cachedFittingSize)
            return cachedFittingSize
        }
        let fit = hostingController.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        cachedFittingSize = fit
        syncDocumentSize(knownFit: fit)
        return fit
    }

    override func layout() {
        super.layout()
        if let cachedFittingSize {
            syncDocumentSize(knownFit: cachedFittingSize)
        } else {
            _ = contentFittingSize()
        }
    }

    private func syncDocumentSize(knownFit: CGSize? = nil) {
        let fit = knownFit ?? contentFittingSize()
        let target = NSSize(width: max(1, ceil(fit.width)), height: max(1, ceil(fit.height)))
        if hostingController.view.frame.size != target {
            hostingController.view.setFrameSize(target)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        let canScrollHorizontally = (documentView?.frame.width ?? 0) > contentView.bounds.width + 1
        let isMostlyVertical = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX)
        if !canScrollHorizontally || isMostlyVertical {
            nextResponder?.scrollWheel(with: event)
            return
        }
        super.scrollWheel(with: event)
    }
}
#else
/// 触屏上直接用系统横向滚动
struct HorizontalPassthroughScrollView<CacheKey: Equatable, Content: View>: View {
    let cacheKey: CacheKey
    var hugsContentWidth: Bool = false
    let content: Content

    init(cacheKey: CacheKey, hugsContentWidth: Bool = false, @ViewBuilder content: () -> Content) {
        self.cacheKey = cacheKey
        self.hugsContentWidth = hugsContentWidth
        self.content = content()
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) { content }
    }
}
#endif
