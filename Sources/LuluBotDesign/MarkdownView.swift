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
    public static let blockSpacing: CGFloat = 10 * DS.platformScale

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
    private static let lineSpacing: CGFloat = 3 * DS.platformScale

    public var body: some View {
        switch block {
        case .paragraph(let text):
            Text(text)
                .font(.system(size: chatFontSize.bodyPointSize))
                .lineSpacing(Self.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level, let text):
            Text(text)
                .font(.system(size: chatFontSize.headingPointSize(level: level), weight: .semibold))
                .padding(.top, (level <= 2 ? 6 : 2) * DS.platformScale)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .image(let alt, let url):
            MarkdownImageRendering.view(alt: alt, url: url, pixelSize: imagePixelSizes[url.path])
        case .codeBlock(let language, let code):
            CodeBlockView(language: language, code: code, chatFontSize: chatFontSize)
        case .blockQuote(let children):
            HStack(alignment: .top, spacing: 10 * DS.platformScale) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(.tertiary)
                    .frame(width: 3 * DS.platformScale)
                MarkdownView(blocks: children, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .list(let ordered, let start, let items):
            ListBlockView(ordered: ordered, start: start, items: items, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
        case .table(let alignments, let header, let rows):
            TableBlockView(alignments: alignments, header: header, rows: rows, chatFontSize: chatFontSize)
        case .thematicBreak:
            Divider()
                .padding(.vertical, 4 * DS.platformScale)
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

    /// 有序列表序号列宽（容纳两位数序号与句点）
    private static let orderedMarkerWidth: CGFloat = 22 * DS.platformScale
    /// 无序列表与任务列表标记列宽
    private static let bulletMarkerWidth: CGFloat = 14 * DS.platformScale
    /// 列表项之间的间距
    private static let itemSpacing: CGFloat = 5 * DS.platformScale

    var body: some View {
        VStack(alignment: .leading, spacing: Self.itemSpacing) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                HStack(alignment: .firstTextBaseline, spacing: 6 * DS.platformScale) {
                    marker(index: index, item: item)
                        .font(.system(size: chatFontSize.bodyPointSize))
                    VStack(alignment: .leading, spacing: Self.itemSpacing) {
                        ForEach(Array(item.blocks.enumerated()), id: \.offset) { _, block in
                            MarkdownBlockView(block: block, imagePixelSizes: imagePixelSizes, chatFontSize: chatFontSize)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    @ViewBuilder
    private func marker(index: Int, item: MarkdownListItem) -> some View {
        if let checked = item.checkbox {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? AnyShapeStyle(BrandTheme.accent) : AnyShapeStyle(.secondary))
                .frame(width: Self.bulletMarkerWidth + 4, alignment: .leading)
        } else if ordered {
            Text("\(start + index).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: Self.orderedMarkerWidth, alignment: .trailing)
        } else {
            Text("•")
                .foregroundStyle(.secondary)
                .frame(width: Self.bulletMarkerWidth, alignment: .center)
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
                    Label(copied ? L("已复制", "Copied") : L("复制", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.subheadline)
                }
                .buttonStyle(.borderless)
                .hoverTextButton()
                .opacity(isHovering || copied || !Self.revealsCopyOnHover ? 1 : 0)
            }
            .padding(.horizontal, 10 * DS.platformScale)
            .frame(height: 26 * DS.platformScale)

            Divider()

            HorizontalPassthroughScrollView {
                Text(code)
                    .font(.system(size: chatFontSize.codePointSize, design: .monospaced))
                    .lineSpacing(2 * DS.platformScale)
                    .fixedSize()
                    .padding(.horizontal, 10 * DS.platformScale)
                    .padding(.vertical, 8 * DS.platformScale)
            }
        }
        .background(.quinary, in: RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(.separator)
        }
        .onHover { isHovering = $0 }
    }
}

// MARK: - 表格

private struct TableBlockView: View {
    let alignments: [MarkdownColumnAlignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]
    let chatFontSize: ChatFontSize

    /// 表格圆角
    private static let cornerRadius: CGFloat = DS.Radius.sm
    /// 单元格最大宽度，超出换行
    private static let maxCellWidth: CGFloat = 320 * DS.platformScale

    var body: some View {
        HorizontalPassthroughScrollView {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { column, text in
                        cell(text, column: column)
                            .font(.system(size: chatFontSize.bodyPointSize, weight: .semibold))
                    }
                }
                .background(.quinary)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Divider()
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { column, text in
                            cell(text, column: column)
                                .font(.system(size: chatFontSize.bodyPointSize))
                        }
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                    .strokeBorder(.separator)
            }
            .padding(1)
        }
    }

    private func cell(_ text: AttributedString, column: Int) -> some View {
        let alignment = alignments.indices.contains(column) ? alignments[column] : .leading
        return CappedWidth(maxWidth: Self.maxCellWidth) {
            Text(text)
                .multilineTextAlignment(alignment.textAlignment)
                .fixedSize(horizontal: false, vertical: true)
        }
            .frame(minWidth: 60, maxWidth: Self.maxCellWidth, alignment: alignment.frameAlignment)
            .padding(.horizontal, 10 * DS.platformScale)
            .padding(.vertical, 6 * DS.platformScale)
            .gridColumnAlignment(alignment.horizontalAlignment)
    }
}

/// 把宽度提议钳到 maxWidth 再交给子视图：横向 ScrollView 给的宽度提议是无限宽，
/// Text 会按单行测高，随后被 frame 限宽换行，多出的行溢出盖住下一行
private struct CappedWidth: Layout {
    let maxWidth: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(ProposedViewSize(width: min(proposal.width ?? maxWidth, maxWidth), height: nil)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

private extension MarkdownColumnAlignment {
    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

#if os(macOS)
/// 仅消费横向滚轮的轻量水平滚动容器：SwiftUI List 内嵌 ScrollView(.horizontal) 在 macOS 上会截断纵向滚轮，
/// 此容器在内容未超宽或主导方向为纵向时直接把滚轮事件透传给外层 List，鼠标停在表格/代码块上也可顺滑纵向滚动
private struct HorizontalPassthroughScrollView<Content: View>: NSViewRepresentable {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    func makeNSView(context: Context) -> PassthroughHorizontalNSScrollView<Content> {
        PassthroughHorizontalNSScrollView(rootView: content)
    }

    func updateNSView(_ scrollView: PassthroughHorizontalNSScrollView<Content>, context: Context) {
        scrollView.update(rootView: content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassthroughHorizontalNSScrollView<Content>, context: Context) -> CGSize? {
        let fitting = nsView.contentFittingSize()
        let width = proposal.width ?? ceil(fitting.width)
        return CGSize(width: width, height: max(1, ceil(fitting.height)))
    }
}

private final class PassthroughHorizontalNSScrollView<Content: View>: NSScrollView {
    private let hostingController: NSHostingController<AnyView>

    init(rootView: Content) {
        let controller = NSHostingController(rootView: AnyView(rootView.fixedSize()))
        controller.sizingOptions = []
        self.hostingController = controller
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

    func update(rootView: Content) {
        hostingController.rootView = AnyView(rootView.fixedSize())
        syncDocumentSize()
    }

    func contentFittingSize() -> CGSize {
        let fit = hostingController.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
        syncDocumentSize(knownFit: fit)
        return fit
    }

    override func layout() {
        super.layout()
        syncDocumentSize()
    }

    private func syncDocumentSize(knownFit: CGSize? = nil) {
        let fit = knownFit ?? hostingController.sizeThatFits(in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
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
private struct HorizontalPassthroughScrollView<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) { content }
    }
}
#endif
