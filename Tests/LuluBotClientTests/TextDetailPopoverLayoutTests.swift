#if os(macOS)
import AppKit
import SwiftUI
#endif
import Foundation
import Testing
import LuluBotCore
@testable import LuluBotDesign

@Suite("文本详情弹窗布局")
struct TextDetailPopoverLayoutTests {
    #if os(macOS)
    /// 用与 Sheet 呈现器相同的 `NSHostingController.sizeThatFits` 路径测量视图尺寸
    @MainActor
    private func measuredSize(for view: some View, width: CGFloat, maxHeight: CGFloat) -> CGSize {
        let hosting = NSHostingController(rootView: view)
        let fitting = hosting.sizeThatFits(in: CGSize(width: width, height: maxHeight))
        return CGSize(width: min(max(fitting.width, 1), width), height: min(max(fitting.height, 1), maxHeight))
    }

    @MainActor
    private func firstScrollView(in root: NSView) -> NSScrollView? {
        if let scrollView = root as? NSScrollView { return scrollView }
        for child in root.subviews {
            if let hit = firstScrollView(in: child) { return hit }
        }
        return nil
    }

    @MainActor
    private func containsMarkdownView(in root: NSView) -> Bool {
        if root is TranscriptMarkdownView { return true }
        return root.subviews.contains { containsMarkdownView(in: $0) }
    }

    /// 900×700 父窗口下阅读 / 详情档的动态宽高
    private static func detailSheetSize(parentSize: CGSize = CGSize(width: 900, height: 700)) -> CGSize {
        MacSheetLayout.size(for: .detail, parentSize: parentSize)
    }

    @Test("TextDetailPopover 超长文本受详情档 Sheet 高度上限约束不撑爆，短文本紧贴自然高度")
    @MainActor
    func textDetailPopoverHeightBoundedForLongTextAndCompactForShortText() {
        let sheetSize = Self.detailSheetSize()
        let width = sheetSize.width
        let maxHeight = sheetSize.height
        func measuredHeight(for text: String) -> CGFloat {
            let view = TextDetailPopover(text: text, maxWidth: width) {
                Text("原文")
                    .font(.headline)
            }
            return measuredSize(for: view, width: width, maxHeight: maxHeight).height
        }

        let shortHeight = measuredHeight(for: "只有一行短文本")
        let longText = (1...40).map { "第 \($0) 行：这是一段用于验证超长文本 Sheet 滚动与高度上限的测试内容。" }.joined(separator: "\n")
        let longHeight = measuredHeight(for: longText)

        // 短文本紧贴自然高度，不应拉满最大高度
        #expect(shortHeight > 40)
        #expect(shortHeight < 140)

        // 超长文本总高度不超过 Sheet 上限，不会被 40 行全文撑爆
        #expect(longHeight <= maxHeight + 1)
        #expect(longHeight >= maxHeight - 40)
    }

    @Test("超长内容滚动容器贴满弹窗左右与底边，滚动条不内缩且底部不被外边距截断")
    @MainActor
    func longContentScrollViewTouchesPopoverEdges() throws {
        let sheetSize = Self.detailSheetSize()
        let width = sheetSize.width
        let maxHeight = sheetSize.height
        let longText = (1...40).map { "第 \($0) 行：验证滚动条贴边与底部无外边距截断。" }.joined(separator: "\n")
        let view = TextDetailPopover(text: longText, maxWidth: width) {
            Text("原文")
                .font(.headline)
        }
        let size = measuredSize(for: view, width: width, maxHeight: maxHeight)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()

        let scrollView = try #require(firstScrollView(in: hosting))
        let frameInHosting = scrollView.convert(scrollView.bounds, to: hosting)
        // 左右与底边严格贴合弹窗边界（误差 1pt 内），无外层 DS.Spacing.xxl 缩进
        #expect(abs(frameInHosting.minX - hosting.bounds.minX) <= 1)
        #expect(abs(frameInHosting.maxX - hosting.bounds.maxX) <= 1)
        let touchesBottom = hosting.isFlipped
            ? abs(frameInHosting.maxY - hosting.bounds.maxY) <= 1
            : abs(frameInHosting.minY - hosting.bounds.minY) <= 1
        #expect(touchesBottom)
    }

    @Test("开启 rendersMarkdown 时使用原生 TranscriptMarkdownView 渲染且高度约束正常")
    @MainActor
    func markdownDetailPopoverUsesTranscriptMarkdownViewAndBoundsHeight() throws {
        let sheetSize = Self.detailSheetSize()
        let width = sheetSize.width
        let maxHeight = sheetSize.height
        func render(_ text: String) -> (hosting: NSHostingView<TextDetailPopover<Text>>, size: CGSize) {
            let view = TextDetailPopover(text: text, maxWidth: width, rendersMarkdown: true) {
                Text("Lulu 回复")
                    .font(.headline)
            }
            let size = measuredSize(for: view, width: width, maxHeight: maxHeight)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            return (hosting, size)
        }

        let short = render("**重点结论**：已确认完成。")
        #expect(containsMarkdownView(in: short.hosting))
        #expect(short.size.height > 40)
        #expect(short.size.height < 140)

        let longMarkdown = (1...35).map { "- **条目 \($0)**：这是一条带 `code` 的 Markdown 协作记录。" }.joined(separator: "\n")
        let long = render(longMarkdown)
        #expect(containsMarkdownView(in: long.hosting))
        #expect(long.size.height <= maxHeight + 1)
        #expect(long.size.height >= maxHeight - 40)
    }

    @Test("胶囊原文 Sheet：引用走 Markdown、划词保持纯文本且短文本紧凑，关闭后恢复焦点并保留草稿")
    @MainActor
    func tokenSheetPresentationAndComposerFocusRestore() async throws {
        _ = NSApplication.shared
        func settle() async {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 900, height: 700),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 900, height: 700))
        textView.string = "未发送的草稿内容"
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        await settle()
        defer { window.orderOut(nil) }

        // 引用胶囊：Markdown 渲染
        let quoteToken = InlineToken(kind: .quote, title: "引用", symbol: InlineToken.quoteSymbol, detail: "**加粗引用**\n- 列表项")
        let quotePresenter = try #require(MacTextDetailSheet.present(token: quoteToken, on: window))
        await settle()
        let quoteSheet = try #require(window.attachedSheet)
        #expect(containsMarkdownView(in: try #require(quoteSheet.contentViewController?.view)))
        let expectedWidth = MacSheetLayout.size(
            for: .detail,
            parentSize: MacSheetLayout.parentContentSize(of: window)
        ).width
        #expect(abs(quoteSheet.frame.width - expectedWidth) < 2)
        await Task.yield()
        quotePresenter.dismiss()
        await settle()
        #expect(window.attachedSheet == nil)
        #expect(window.firstResponder === textView)
        #expect(textView.string == "未发送的草稿内容")

        // 划词胶囊：纯文本、长内容受高度上限约束，关闭后恢复输入框焦点
        let longSelection = InlineToken(
            kind: .selection,
            title: "选区",
            symbol: "text.quote",
            detail: (1...40).map { "第 \($0) 行：一段划词原文" }.joined(separator: "\n")
        )
        var dismissed = false
        let selectionPresenter = try #require(MacTextDetailSheet.present(token: longSelection, on: window) {
            dismissed = true
        })
        await settle()
        let selectionSheet = try #require(window.attachedSheet)
        #expect(!containsMarkdownView(in: try #require(selectionSheet.contentViewController?.view)))
        let maxHeight = MacSheetLayout.size(
            for: .detail,
            parentSize: MacSheetLayout.parentContentSize(of: window)
        ).height
        #expect(selectionSheet.frame.height <= maxHeight + 1)
        await Task.yield()
        selectionPresenter.dismiss()
        await settle()
        #expect(dismissed)
        #expect(window.attachedSheet == nil)
        #expect(window.firstResponder === textView)
        #expect(textView.string == "未发送的草稿内容")

        // 短文本胶囊：Sheet 保持紧凑高度
        let shortToken = InlineToken(kind: .selection, title: "选区", symbol: "text.quote", detail: "一行短文本")
        let shortPresenter = try #require(MacTextDetailSheet.present(token: shortToken, on: window))
        await settle()
        let shortSheet = try #require(window.attachedSheet)
        #expect(shortSheet.frame.height > 40)
        #expect(shortSheet.frame.height < 160)
        await Task.yield()
        shortPresenter.dismiss()
        await settle()
    }
    #endif
}
