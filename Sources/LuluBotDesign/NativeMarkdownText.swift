import LuluBotCore
import SwiftUI

/// 在 SwiftUI 里嵌入原生 Markdown 正文（与对话回复同一套渲染与主题，Mac 与 iOS 共用）：
/// 尺寸按建议宽度直接算出，短文本按实际宽度收缩（群聊气泡贴合内容）；含代码块、表格时撑满可用宽度。
/// 只渲染文字；独占一段的图片由调用方按 `MarkdownDocument.segments` 切出后用图片视图显示。
public struct NativeMarkdownText: View {
    let markdown: String
    let chatFontSize: ChatFontSize
    let mentionNames: [String]
    let fillsWidth: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.remoteFiles) private var remoteFiles

    /// - Parameter fillsWidth: 撑满可用宽度（代码块、表格等块级内容不随文字收缩）
    public init(_ markdown: String, chatFontSize: ChatFontSize, mentionNames: [String] = [], fillsWidth: Bool = false) {
        self.markdown = markdown
        self.chatFontSize = chatFontSize
        self.mentionNames = mentionNames
        self.fillsWidth = fillsWidth
    }

    private var configuration: TranscriptMarkdownView.Configuration {
        .init(
            markdown: markdown,
            chatFontSize: chatFontSize,
            mentionNames: mentionNames,
            homeDirectory: remoteFiles.homeDirectory
        )
    }

    public var body: some View {
        let configuration = configuration
        NativeTranscriptTextRepresentable<TranscriptMarkdownView>(configuration: configuration, fillsWidth: fillsWidth) { view in
            view.configure(configuration)
            view.onOpenURL = { openURL($0) }
        }
    }
}

/// 可嵌进 SwiftUI 的对话原生文本视图：尺寸只由配置与宽度决定，能在显示前静态算出
@MainActor
protocol NativeTranscriptTextView: TranscriptPlatformView {
    associatedtype Configuration: Equatable
    init()
    static func size(for configuration: Configuration, width: CGFloat) -> CGSize
}

extension TranscriptMarkdownView: NativeTranscriptTextView {}

/// 未给出建议宽度（求理想尺寸）时按这个宽度排版
private let idealLayoutWidth: CGFloat = DS.Layout.cardMaxWidth

@MainActor
private func fittingSize<View: NativeTranscriptTextView>(
    _ type: View.Type,
    _ configuration: View.Configuration,
    fillsWidth: Bool,
    proposal: ProposedViewSize
) -> CGSize {
    let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? idealLayoutWidth
    let size = View.size(for: configuration, width: width)
    return fillsWidth ? CGSize(width: width, height: size.height) : size
}

/// 回复正文与用户气泡正文共用的 SwiftUI 桥接：`update` 里把配置与回调交给原生视图
#if canImport(UIKit)
struct NativeTranscriptTextRepresentable<View: NativeTranscriptTextView>: UIViewRepresentable {
    let configuration: View.Configuration
    let fillsWidth: Bool
    let update: (View) -> Void

    func makeUIView(context _: Context) -> View { View() }

    func updateUIView(_ view: View, context _: Context) {
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView _: View, context _: Context) -> CGSize? {
        fittingSize(View.self, configuration, fillsWidth: fillsWidth, proposal: proposal)
    }
}
#elseif canImport(AppKit)
struct NativeTranscriptTextRepresentable<View: NativeTranscriptTextView>: NSViewRepresentable {
    let configuration: View.Configuration
    let fillsWidth: Bool
    let update: (View) -> Void

    func makeNSView(context _: Context) -> View { View() }

    func updateNSView(_ view: View, context _: Context) {
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: View, context _: Context) -> CGSize? {
        fittingSize(View.self, configuration, fillsWidth: fillsWidth, proposal: proposal)
    }
}
#endif
