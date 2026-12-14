import LuluBotCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

// 「点击查看原文」类文本详情弹窗的唯一入口（Mac 与 iOS 共用）：
// - SwiftUI 视图一律用 `.textDetailPopover(...)`：Mac 是限定在聊天消息区里展开的系统 `.popover`，不抢窗口焦点；iOS 是可拖动高度的 sheet；
// - Mac 输入框 NSTextView 里的胶囊没有 SwiftUI 视图可挂，用 `TextDetailPopoverController`（系统 `NSPopover`）；
// - 两者共用同一份内容视图 `TextDetailPopover`，外观、宽度与高度上限完全一致。
// 其它文件不得直接构造 `TextDetailPopover`（DesignTokenUsageTests 守卫）。

/// 文本详情弹窗内容：「头部 + 拷贝按钮 + 滚动正文（纯文本或原生 Markdown）」
struct TextDetailPopover<Header: View>: View {
    let text: String
    let copyHelp: String
    /// 正文最大高度（Mac；放在消息区里空间不够时由调用方压低）
    let maxHeight: CGFloat
    /// 是否用原生 `NativeMarkdownText`（`TranscriptMarkdownView`）渲染正文（如 Bot 互聊消息）
    let rendersMarkdown: Bool
    private let header: Header

    @Environment(\.chatFontSize) private var chatFontSize

    init(
        text: String,
        copyHelp: String = L("拷贝原文", "Copy Text"),
        maxHeight: CGFloat = DS.Layout.popoverMaxHeight,
        rendersMarkdown: Bool = false,
        @ViewBuilder header: () -> Header
    ) {
        self.text = text
        self.copyHelp = copyHelp
        self.maxHeight = maxHeight
        self.rendersMarkdown = rendersMarkdown
        self.header = header()
    }

    private var bodyContent: some View {
        Group {
            if rendersMarkdown {
                NativeMarkdownText(text, chatFontSize: chatFontSize, fillsWidth: true)
            } else {
                Text(text)
                    .font(.body)
                    .lineSpacing(DS.Typography.lineSpacing)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, DS.Spacing.xxl)
        .padding(.top, DS.Spacing.sm)
        .padding(.bottom, DS.Spacing.xxl)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Spacing.sm) {
                header
                Spacer(minLength: DS.Spacing.sm)
                CopyIconButton(
                    text: text,
                    size: DS.Control.smallIconButtonSize,
                    copyHelp: copyHelp
                )
            }
            .padding(.top, DS.Spacing.xxl)
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.bottom, DS.Spacing.sm)

            #if os(iOS)
            // sheet 由用户拖动高度，ScrollView 贴满左右与底边（滚动条贴边、内容顺着底边自然滑出）
            ScrollView { bodyContent }
            #else
            ViewThatFits(in: .vertical) {
                bodyContent
                ScrollView {
                    bodyContent
                }
            }
            .frame(maxHeight: maxHeight)
            #endif
        }
        #if os(macOS)
        .frame(width: DS.Layout.popoverWidth)
        #endif
    }
}

/// 文本型内联标签（`.selection` / `.quote`）的弹窗头部：类型图标 + 标题
private struct InlineTokenDetailHeader: View {
    let token: InlineToken

    var body: some View {
        Image(systemName: token.symbol)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(DS.SemanticColor.color(for: token.kind))
        Text(token.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
    }
}

/// 内联标签原文弹窗内容（SwiftUI 入口与 Mac NSPopover 入口共用）
private struct InlineTokenDetailContent: View {
    let token: InlineToken
    let text: String
    var maxHeight: CGFloat = DS.Layout.popoverMaxHeight

    var body: some View {
        TextDetailPopover(
            text: text,
            maxHeight: maxHeight,
            rendersMarkdown: token.kind == .quote
        ) {
            InlineTokenDetailHeader(token: token)
        }
    }
}

public extension View {
    /// 在当前视图上挂载文本详情弹窗（任意头部）：Mac 为限定在聊天消息区里展开的 popover，iOS 为 sheet
    func textDetailPopover<Header: View>(
        isPresented: Binding<Bool>,
        text: String,
        rendersMarkdown: Bool = false,
        @ViewBuilder header: @escaping () -> Header
    ) -> some View {
        #if os(iOS)
        sheet(isPresented: isPresented) {
            TextDetailPopover(text: text, rendersMarkdown: rendersMarkdown, header: header)
                .detailSheetPresentation()
        }
        #else
        containedPopover(isPresented: isPresented, maxHeight: DS.Layout.popoverMaxHeight) { maxHeight in
            TextDetailPopover(text: text, maxHeight: maxHeight, rendersMarkdown: rendersMarkdown, header: header)
        }
        #endif
    }

    /// 在当前视图上挂载文本型内联标签的原文弹窗（`token` 非空且带可查看原文时弹出）：
    /// Mac 为限定在聊天消息区里展开的 popover，iOS 为 sheet
    func textDetailPopover(token: Binding<InlineToken?>) -> some View {
        #if os(iOS)
        sheet(item: token) { token in
            if let text = token.previewableDetailText {
                InlineTokenDetailContent(token: token, text: text)
                    .detailSheetPresentation()
            }
        }
        #else
        containedPopover(
            isPresented: Binding(get: { token.wrappedValue != nil }, set: { if !$0 { token.wrappedValue = nil } }),
            maxHeight: DS.Layout.popoverMaxHeight
        ) { maxHeight in
            if let current = token.wrappedValue, let text = current.previewableDetailText {
                InlineTokenDetailContent(token: current, text: text, maxHeight: maxHeight)
            }
        }
        #endif
    }
}

#if os(macOS)
/// Mac 输入框（NSTextView）内联胶囊的原文弹窗：系统 `NSPopover`（transient），内容与 SwiftUI 入口同一份；
/// 弹出时不改变 key 窗口与第一响应者，输入框光标与编辑不受影响，点击弹窗内文字才会让弹窗接收选字与 `⌘C`。
@MainActor
public final class TextDetailPopoverController: NSObject, NSPopoverDelegate {
    private var popover: NSPopover?
    private var shownTokenId: String?
    /// 触发上次 transient 关闭的鼠标事件时间戳：同一次点击已关掉同一胶囊的弹窗时，不再重开
    private var closedByEventTimestamp: TimeInterval?
    private var closedTokenId: String?

    override public init() {}

    /// 切换胶囊原文弹窗：同一胶囊再次点击即收起，其它胶囊则改为弹出新的
    public func toggle(
        token: InlineToken,
        relativeTo rect: NSRect,
        of view: NSView,
        preferredEdge: NSRectEdge,
        triggeringEvent event: NSEvent
    ) {
        if let popover, popover.isShown {
            let isSameToken = shownTokenId == token.id
            popover.performClose(nil)
            if isSameToken { return }
        } else if closedTokenId == token.id, closedByEventTimestamp == event.timestamp {
            return
        }
        guard let text = token.previewableDetailText else { return }

        let hosting = NSHostingController(rootView: InlineTokenDetailContent(token: token, text: text))
        hosting.sizingOptions = .preferredContentSize
        let created = NSPopover()
        created.behavior = .transient
        created.animates = true
        created.contentViewController = hosting
        created.delegate = self
        created.show(relativeTo: rect, of: view, preferredEdge: preferredEdge)
        popover = created
        shownTokenId = token.id
    }

    public func popoverWillClose(_ notification: Notification) {
        closedTokenId = shownTokenId
        closedByEventTimestamp = NSApp.currentEvent?.timestamp
    }

    public func popoverDidClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === popover else { return }
        popover = nil
        shownTokenId = nil
    }
}
#endif
