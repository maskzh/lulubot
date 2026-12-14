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
    @Test("TextDetailPopover 超长文本受 popoverMaxHeight 约束不撑爆，短文本紧贴自然高度")
    @MainActor
    func textDetailPopoverHeightBoundedForLongTextAndCompactForShortText() {
        func measuredSize(for text: String) -> CGSize {
            let view = TextDetailPopover(text: text) {
                Text("原文")
                    .font(.headline)
            }
            let hosting = NSHostingView(rootView: view)
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
            return hosting.fittingSize
        }

        let shortSize = measuredSize(for: "只有一行短文本")
        let longText = (1...40).map { "第 \($0) 行：这是一段用于验证超长文本浮层滚动与高度上限的测试内容。" }.joined(separator: "\n")
        let longSize = measuredSize(for: longText)

        // 短文本紧贴自然高度，不应拉满最大高度
        #expect(shortSize.height > 40)
        #expect(shortSize.height < 140)

        // 超长文本高度受 popoverMaxHeight + 头部与内边距限制，不能被 40 行全文撑爆
        let upperBound = DS.Layout.popoverMaxHeight + 100
        #expect(longSize.height >= DS.Layout.popoverMaxHeight)
        #expect(longSize.height <= upperBound)
    }

    @Test("超长内容滚动容器贴满弹窗左右与底边，滚动条不内缩且底部不被外边距截断")
    @MainActor
    func longContentScrollViewTouchesPopoverEdges() throws {
        let longText = (1...40).map { "第 \($0) 行：验证滚动条贴边与底部无外边距截断。" }.joined(separator: "\n")
        let view = TextDetailPopover(text: longText) {
            Text("原文")
                .font(.headline)
        }
        let hosting = NSHostingView(rootView: view)
        hosting.invalidateIntrinsicContentSize()
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()

        func firstScrollView(in root: NSView) -> NSScrollView? {
            if let sv = root as? NSScrollView { return sv }
            for child in root.subviews {
                if let hit = firstScrollView(in: child) { return hit }
            }
            return nil
        }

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
        func render(_ text: String) -> (hosting: NSHostingView<TextDetailPopover<Text>>, size: CGSize) {
            let view = TextDetailPopover(text: text, rendersMarkdown: true) {
                Text("Lulu 回复")
                    .font(.headline)
            }
            let hosting = NSHostingView(rootView: view)
            hosting.invalidateIntrinsicContentSize()
            hosting.layoutSubtreeIfNeeded()
            let size = hosting.fittingSize
            hosting.frame = NSRect(origin: .zero, size: size)
            hosting.layoutSubtreeIfNeeded()
            return (hosting, size)
        }

        func containsMarkdownView(in root: NSView) -> Bool {
            if root is TranscriptMarkdownView { return true }
            return root.subviews.contains { containsMarkdownView(in: $0) }
        }

        let short = render("**重点结论**：已确认完成。")
        #expect(containsMarkdownView(in: short.hosting))
        #expect(short.size.height > 40)
        #expect(short.size.height < 140)

        let longMarkdown = (1...35).map { "- **条目 \($0)**：这是一条带 `code` 的 Markdown 协作记录。" }.joined(separator: "\n")
        let long = render(longMarkdown)
        #expect(containsMarkdownView(in: long.hosting))
        #expect(long.size.height >= DS.Layout.popoverMaxHeight)
        #expect(long.size.height <= DS.Layout.popoverMaxHeight + 100)
    }

    @Test("引用胶囊弹窗使用原生 Markdown 渲染，划词胶囊保持纯文本")
    @MainActor
    func quoteTokenPopoverRendersMarkdownWhileSelectionStaysPlainText() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }

        let anchor = NSRect(x: 20, y: 200, width: 60, height: 18)
        func click(at time: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        func containsMarkdownView(in root: NSView) -> Bool {
            if root is TranscriptMarkdownView { return true }
            return root.subviews.contains { containsMarkdownView(in: $0) }
        }
        func popoverView() -> NSView? {
            NSApp.windows.first { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }?.contentViewController?.view
        }

        let controller = TextDetailPopoverController()
        let quoteToken = InlineToken(kind: .quote, title: "引用", symbol: InlineToken.quoteSymbol, detail: "**加粗引用**\n- 列表项")
        controller.toggle(token: quoteToken, relativeTo: anchor, of: textView, preferredEdge: .minY, triggeringEvent: try click(at: 10))
        let quoteView = try #require(popoverView())
        #expect(containsMarkdownView(in: quoteView))

        let selectionToken = InlineToken(kind: .selection, title: "选区", symbol: "text.quote", detail: "**纯文本划词**")
        controller.toggle(token: selectionToken, relativeTo: anchor, of: textView, preferredEdge: .minY, triggeringEvent: try click(at: 11))
        let selectionView = try #require(popoverView())
        #expect(!containsMarkdownView(in: selectionView))

        controller.toggle(token: selectionToken, relativeTo: anchor, of: textView, preferredEdge: .minY, triggeringEvent: try click(at: 12))
    }

    @Test("输入框胶囊原文弹窗用系统 NSPopover：宽度与 SwiftUI 入口一致、不抢第一响应者、同胶囊再点收起")
    @MainActor
    func composerTokenPopoverKeepsFirstResponderAndToggles() throws {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 320))
        window.contentView = textView
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        defer { window.orderOut(nil) }

        let token = InlineToken(kind: .selection, title: "选区", symbol: "text.quote", detail: "一段划词原文")
        let anchor = NSRect(x: 20, y: 200, width: 60, height: 18)
        func click(at time: TimeInterval) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        func popoverWindows() -> [NSWindow] {
            NSApp.windows.filter { $0.isVisible && String(describing: type(of: $0)).contains("Popover") }
        }

        let controller = TextDetailPopoverController()
        controller.toggle(token: token, relativeTo: anchor, of: textView, preferredEdge: .minY, triggeringEvent: try click(at: 1))
        let shown = try #require(popoverWindows().first)
        #expect(abs(try #require(shown.contentViewController?.view.fittingSize.width) - DS.Layout.popoverWidth) < 1)
        #expect(window.firstResponder === textView)

        controller.toggle(token: token, relativeTo: anchor, of: textView, preferredEdge: .minY, triggeringEvent: try click(at: 2))
        #expect(window.firstResponder === textView)
        #expect(!shown.isVisible || popoverWindows().isEmpty)
    }
    #endif
}
