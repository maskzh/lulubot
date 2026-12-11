import LuluBotCore
import SwiftUI

/// 在 SwiftUI 里嵌入原生 Markdown 正文（与对话回复同一套渲染与主题，Mac 与 iOS 共用）：
/// 尺寸按建议宽度直接算出，短文本按实际宽度收缩（群聊气泡贴合内容）；含代码块、表格时撑满可用宽度。
/// 只渲染文字；独占一段的图片由调用方按 `MarkdownDocument.segments` 切出后用图片视图显示。
public struct NativeMarkdownText: View {
    let configuration: TranscriptMarkdownView.Configuration
    let fillsWidth: Bool
    @Environment(\.openURL) private var openURL

    /// - Parameter fillsWidth: 撑满可用宽度（代码块、表格等块级内容不随文字收缩）
    public init(_ markdown: String, chatFontSize: ChatFontSize, mentionNames: [String] = [], fillsWidth: Bool = false) {
        configuration = .init(markdown: markdown, chatFontSize: chatFontSize, mentionNames: mentionNames)
        self.fillsWidth = fillsWidth
    }

    public var body: some View {
        NativeMarkdownRepresentable(configuration: configuration, fillsWidth: fillsWidth) { openURL($0) }
    }
}

/// 未给出建议宽度（求理想尺寸）时按这个宽度排版
private let idealLayoutWidth: CGFloat = DS.Layout.cardMaxWidth

@MainActor
private func fittingSize(_ configuration: TranscriptMarkdownView.Configuration, fillsWidth: Bool, proposal: ProposedViewSize) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealLayoutWidth
    let size = TranscriptMarkdownView.size(for: configuration, width: width)
    return fillsWidth ? CGSize(width: width, height: size.height) : size
}

#if canImport(UIKit)
private struct NativeMarkdownRepresentable: UIViewRepresentable {
    let configuration: TranscriptMarkdownView.Configuration
    let fillsWidth: Bool
    let onOpenURL: (URL) -> Void

    func makeUIView(context _: Context) -> TranscriptMarkdownView { TranscriptMarkdownView() }

    func updateUIView(_ view: TranscriptMarkdownView, context _: Context) {
        view.configure(configuration)
        view.onOpenURL = onOpenURL
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView _: TranscriptMarkdownView, context _: Context) -> CGSize? {
        fittingSize(configuration, fillsWidth: fillsWidth, proposal: proposal)
    }
}
#elseif canImport(AppKit)
private struct NativeMarkdownRepresentable: NSViewRepresentable {
    let configuration: TranscriptMarkdownView.Configuration
    let fillsWidth: Bool
    let onOpenURL: (URL) -> Void

    func makeNSView(context _: Context) -> TranscriptMarkdownView { TranscriptMarkdownView() }

    func updateNSView(_ view: TranscriptMarkdownView, context _: Context) {
        view.configure(configuration)
        view.onOpenURL = onOpenURL
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: TranscriptMarkdownView, context _: Context) -> CGSize? {
        fittingSize(configuration, fillsWidth: fillsWidth, proposal: proposal)
    }
}
#endif
