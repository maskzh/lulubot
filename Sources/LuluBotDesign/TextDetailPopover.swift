import LuluBotCore
import SwiftUI
#if os(macOS)
import AppKit
#endif

// 「点击查看原文」类文本详情弹窗的唯一入口（Mac 与 iOS 共用）：
// - SwiftUI 视图用 `.textDetailPopover(...)`：Mac 经窗口级 `MacSheetPresenter` 呈现居中 Sheet（不挂在 NSTableView cell 的 NSHostingView 上），iOS 是可拖动高度的 sheet；
// - Mac 气泡正文 / 输入框 NSTextView 里的胶囊没有 SwiftUI 视图入口，用 `MacTextDetailSheet.present(...)`（同一个呈现器与内容视图）；
// - 两者共用同一份内容视图 `TextDetailPopover`，外观、宽度与高度上限一致。
// 其它文件不得直接构造 `TextDetailPopover`（DesignTokenUsageTests 守卫）。

/// 文本详情弹窗内容：「头部 + 拷贝 / 关闭按钮 + 滚动正文（纯文本或原生 Markdown）」
struct TextDetailPopover<Header: View>: View {
    let text: String
    let copyHelp: String
    /// 内容宽度（Mac Sheet 按父窗口封顶；iOS sheet 忽略）
    let maxWidth: CGFloat
    /// 内容最大高度（Mac Sheet 按父窗口封顶；iOS sheet 忽略）
    let maxHeight: CGFloat
    /// 是否用原生 `NativeMarkdownText`（`TranscriptMarkdownView`）渲染正文（如 Bot 互聊消息）
    let rendersMarkdown: Bool
    /// Mac Sheet 关闭动作；iOS 无关闭按钮（下滑 / 拖动关闭）
    let onClose: (() -> Void)?
    private let header: Header

    @Environment(\.chatFontSize) private var chatFontSize

    init(
        text: String,
        copyHelp: String = L("拷贝原文", "Copy Text"),
        maxWidth: CGFloat = DS.Layout.macSheetWidth,
        maxHeight: CGFloat = DS.Layout.macDetailSheetMaxHeight,
        rendersMarkdown: Bool = false,
        onClose: (() -> Void)? = nil,
        @ViewBuilder header: () -> Header
    ) {
        self.text = text
        self.copyHelp = copyHelp
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.rendersMarkdown = rendersMarkdown
        self.onClose = onClose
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
                #if os(macOS)
                if let onClose {
                    MacSheetCloseButton(action: onClose)
                }
                #endif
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
            #endif
        }
        #if os(macOS)
        .frame(width: maxWidth)
        .frame(maxHeight: maxHeight, alignment: .top)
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

/// 内联标签原文弹窗内容（SwiftUI 入口与 AppKit 胶囊入口共用）
private struct InlineTokenDetailContent: View {
    let token: InlineToken
    let text: String
    var maxWidth: CGFloat = DS.Layout.macSheetWidth
    var maxHeight: CGFloat = DS.Layout.macDetailSheetMaxHeight
    var onClose: (() -> Void)? = nil

    var body: some View {
        TextDetailPopover(
            text: text,
            maxWidth: maxWidth,
            maxHeight: maxHeight,
            rendersMarkdown: token.kind == .quote,
            onClose: onClose
        ) {
            InlineTokenDetailHeader(token: token)
        }
    }
}

public extension View {
    /// 在当前视图上挂载文本详情弹窗（任意头部）：Mac 为窗口级居中 Sheet，iOS 为 sheet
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
        macWindowSheet(
            isPresented: isPresented,
            width: DS.Layout.macSheetWidth,
            maxHeight: DS.Layout.macDetailSheetMaxHeight
        ) { context in
            TextDetailPopover(
                text: text,
                maxWidth: context.width,
                maxHeight: context.maxHeight,
                rendersMarkdown: rendersMarkdown,
                onClose: context.close,
                header: header
            )
        }
        #endif
    }

    /// 在当前视图上挂载文本型内联标签的原文弹窗（`token` 非空且带可查看原文时弹出）：
    /// Mac 为窗口级居中 Sheet，iOS 为 sheet
    func textDetailPopover(token: Binding<InlineToken?>) -> some View {
        #if os(iOS)
        sheet(item: token) { token in
            if let text = token.previewableDetailText {
                InlineTokenDetailContent(token: token, text: text)
                    .detailSheetPresentation()
            }
        }
        #else
        macWindowSheet(
            isPresented: Binding(
                get: { token.wrappedValue != nil },
                set: { if !$0 { token.wrappedValue = nil } }
            ),
            width: DS.Layout.macSheetWidth,
            maxHeight: DS.Layout.macDetailSheetMaxHeight
        ) { context in
            if let current = token.wrappedValue, let text = current.previewableDetailText {
                InlineTokenDetailContent(
                    token: current,
                    text: text,
                    maxWidth: context.width,
                    maxHeight: context.maxHeight,
                    onClose: context.close
                )
            }
        }
        #endif
    }
}

#if os(macOS)
/// Mac 文本型内联胶囊原文 Sheet 的统一入口（AppKit 气泡正文与输入框共用）
@MainActor
public enum MacTextDetailSheet {
    /// 在父窗口弹出 token 原文 Sheet；`onDismiss` 在关闭完成后回调（输入框用于恢复焦点）
    @discardableResult
    public static func present(
        token: InlineToken,
        on parentWindow: NSWindow,
        onDismiss: (() -> Void)? = nil
    ) -> MacSheetPresenter? {
        guard let text = token.previewableDetailText else { return nil }
        return MacSheetPresenter.present(
            on: parentWindow,
            width: DS.Layout.macSheetWidth,
            maxHeight: DS.Layout.macDetailSheetMaxHeight,
            onDismiss: onDismiss
        ) { context in
            InlineTokenDetailContent(
                token: token,
                text: text,
                maxWidth: context.width,
                maxHeight: context.maxHeight,
                onClose: context.close
            )
        }
    }
}
#endif
