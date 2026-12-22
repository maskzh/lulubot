import AppKit
import LuluBotDesign
import SwiftUI

/// 对话流表格：不画选中与焦点
final class TranscriptTableView: NSTableView {
    /// 拖动缩放窗口结束
    var onEndLiveResize: () -> Void = {}
    override var acceptsFirstResponder: Bool { false }
    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        onEndLiveResize()
    }
}

/// 居中阅读列：与输入框同宽同边距；单元格按自身宽度推出列的位置，窗口缩放时自动跟随
enum TranscriptColumn {
    static func width(in rowWidth: CGFloat) -> CGFloat {
        max(1, min(rowWidth - WindowLayout.edgeHorizontalInset * 2, WindowLayout.maxContentWidth))
    }

    /// 单元格里内容列的位置（上方留出行顶内边距）
    static func frame(in bounds: CGRect, topPadding: CGFloat) -> CGRect {
        let width = width(in: bounds.width)
        return CGRect(x: (bounds.width - width) / 2, y: topPadding, width: width, height: max(0, bounds.height - topPadding))
    }
}

/// 托管共享 SwiftUI 行视图的单元格
final class HostedRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("transcript-hosted")
    let host = NSHostingView(rootView: AnyView(EmptyView()))
    var topPadding: CGFloat = 0 { didSet { needsLayout = true } }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        host.sizingOptions = []
        addSubview(host)
    }

    required init?(coder _: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        host.frame = TranscriptColumn.frame(in: bounds, topPadding: topPadding)
    }
}

/// 回复正文单元格：原生 Markdown 视图，悬停时显示该回复的操作栏
final class MarkdownRowCell: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("transcript-markdown")
    let markdownView = TranscriptMarkdownView()
    /// 列表顶部留白（行外）
    var topPadding: CGFloat = 0 { didSet { needsLayout = true } }
    /// 行上外补
    var blockTopPadding: CGFloat = 0 { didSet { needsLayout = true } }
    /// 行下外补
    var blockBottomPadding: CGFloat = 0 { didSet { needsLayout = true } }
    /// 列表尾部留白（行外）
    var bottomMargin: CGFloat = 0 { didSet { needsLayout = true } }
    var onHover: (Bool) -> Void = { _ in }

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        addSubview(markdownView)
    }

    required init?(coder _: NSCoder) { nil }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let width = TranscriptColumn.width(in: bounds.width)
        let x = (bounds.width - width) / 2
        let height = max(0, bounds.height - topPadding - blockTopPadding - blockBottomPadding - bottomMargin)
        markdownView.frame = CGRect(x: x, y: topPadding + blockTopPadding, width: width, height: height)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with _: NSEvent) { onHover(true) }
    override func mouseExited(with _: NSEvent) { onHover(false) }

    override func prepareForReuse() {
        super.prepareForReuse()
        onHover(false)
    }
}
