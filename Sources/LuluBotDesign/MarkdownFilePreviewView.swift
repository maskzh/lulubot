import LuluBotClient
import LuluBotCore
import SwiftUI

/// Markdown 本地文件的原生渲染正文（Mac 预览窗与 iOS Sheet 共用）：
/// 与对话回复共用 `NativeMarkdownText`（`TranscriptMarkdownView` / `MarkdownView`），独占一段的图片经 `MarkdownImageRendering` 渲染。
public struct MarkdownFilePreviewContent: View {
    let markdown: String

    @Environment(\.chatFontSize) private var chatFontSize
    @Environment(\.remoteFiles) private var remoteFiles

    /// 宽屏阅读区最大行宽（避免 Mac 宽窗下单行过长影响阅读体验）
    private static let maxReadingWidth: CGFloat = 760

    public init(markdown: String) {
        self.markdown = markdown
    }

    private var segments: [MarkdownSegment] {
        MarkdownDocument.segments(markdown, homeDirectory: remoteFiles.homeDirectory)
    }

    public var body: some View {
        ScrollView {
            Group {
                if segments.isEmpty {
                    Text(L("空文件", "Empty file"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, DS.Spacing.xxl)
                } else {
                    VStack(alignment: .leading, spacing: MarkdownView.blockSpacing) {
                        ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                            switch segment {
                            case .markdown(let text):
                                NativeMarkdownText(text, chatFontSize: chatFontSize, fillsWidth: true)
                            case .image(let alt, let url):
                                MarkdownImageRendering.view(alt: alt, url: url, pixelSize: nil)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: Self.maxReadingWidth, alignment: .leading)
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.vertical, DS.Spacing.xxl)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

#if os(iOS)
/// iOS 端 Markdown 文件 `.pageSheet` 预览页（标题栏左侧关闭、右侧系统分享）
public struct MarkdownFilePreviewSheet: View {
    let title: String
    let markdown: String
    let fileURL: URL
    let onOpenURL: (URL) -> Void
    let onClose: () -> Void

    public init(
        title: String,
        markdown: String,
        fileURL: URL,
        onOpenURL: @escaping (URL) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.title = title
        self.markdown = markdown
        self.fileURL = fileURL
        self.onOpenURL = onOpenURL
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            MarkdownFilePreviewContent(markdown: markdown)
                .environment(\.chatFontSize, .mobile)
                .environment(\.openURL, OpenURLAction { url in
                    onOpenURL(url)
                    return .handled
                })
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel(L("关闭", "Close"))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        ShareLink(item: fileURL) {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel(L("分享", "Share"))
                    }
                }
        }
    }
}
#endif
