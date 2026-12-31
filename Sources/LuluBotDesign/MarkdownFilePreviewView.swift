import LuluBotClient
import LuluBotCore
import SwiftUI

/// Markdown 本地文件的原生渲染正文（Mac 预览窗与 iOS Sheet 共用）：
/// 与对话回复共用 `NativeMarkdownText`（`TranscriptMarkdownView` / `MarkdownView`），
/// 经 `MarkdownDocument.previewSegments` 按块级/列表项边界分片并配合 `LazyVStack` 按需排版，避免长文件阻塞主线程。
public struct MarkdownFilePreviewContent: View {
    let markdown: String
    let precomputedSegments: [MarkdownSegment]?

    @Environment(\.chatFontSize) private var chatFontSize
    @Environment(\.remoteFiles) private var remoteFiles
    @State private var asyncSegments: [MarkdownSegment]?

    /// 宽屏阅读区最大行宽（避免 Mac 宽窗下单行过长影响阅读体验）
    private static let maxReadingWidth: CGFloat = 760
    /// 小文件同步分片阈值（不超过此大小的文档首帧直接同步切分，避免闪烁加载占位）
    private static let syncSegmentUTF8Threshold = 16 * 1024

    private struct SegmentCacheKey: Equatable {
        let markdown: String
        let homeDirectory: String?
    }

    public init(markdown: String, segments: [MarkdownSegment]? = nil) {
        self.markdown = markdown
        self.precomputedSegments = segments
    }

    private var activeSegments: [MarkdownSegment]? {
        if let precomputedSegments { return precomputedSegments }
        if let asyncSegments { return asyncSegments }
        if markdown.utf8.count <= Self.syncSegmentUTF8Threshold {
            return MarkdownDocument.previewSegments(markdown, homeDirectory: remoteFiles.homeDirectory)
        }
        return nil
    }

    public var body: some View {
        ScrollView {
            Group {
                if let segments = activeSegments {
                    if segments.isEmpty {
                        Text(L("空文件", "Empty file"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, DS.Spacing.xxl)
                    } else {
                        LazyVStack(alignment: .leading, spacing: MarkdownCache.blockSpacing) {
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
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, DS.Spacing.xxl)
                }
            }
            .frame(maxWidth: Self.maxReadingWidth, alignment: .leading)
            .padding(.horizontal, DS.Spacing.xxl)
            .padding(.vertical, DS.Spacing.xxl)
            .frame(maxWidth: .infinity, alignment: .center)
        }
        .task(id: SegmentCacheKey(markdown: markdown, homeDirectory: remoteFiles.homeDirectory)) {
            guard precomputedSegments == nil, markdown.utf8.count > Self.syncSegmentUTF8Threshold else { return }
            let source = markdown
            let homeDir = remoteFiles.homeDirectory
            let computed = await Task.detached(priority: .userInitiated) {
                MarkdownDocument.previewSegments(source, homeDirectory: homeDir)
            }.value
            guard !Task.isCancelled else { return }
            asyncSegments = computed
        }
    }
}

#if os(iOS)
/// iOS 端 Markdown 文件 `.pageSheet` 预览页（标题栏左侧关闭、右侧拷贝原文与系统分享）
public struct MarkdownFilePreviewSheet: View {
    let title: String
    let markdown: String
    let segments: [MarkdownSegment]?
    let fileURL: URL
    let onOpenURL: (URL) -> Void
    let onClose: () -> Void

    @State private var copied = false

    /// 拷贝成功图标的短暂停留时长（秒）
    private static let copiedFeedbackDuration: TimeInterval = 1.5

    public init(
        title: String,
        markdown: String,
        segments: [MarkdownSegment]? = nil,
        fileURL: URL,
        onOpenURL: @escaping (URL) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.title = title
        self.markdown = markdown
        self.segments = segments
        self.fileURL = fileURL
        self.onOpenURL = onOpenURL
        self.onClose = onClose
    }

    public var body: some View {
        NavigationStack {
            MarkdownFilePreviewContent(markdown: markdown, segments: segments)
                .environment(\.chatFontSize, .mobile)
                .environment(\.openURL, OpenURLAction { url in
                    onOpenURL(url)
                    return .handled
                })
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(role: .close, action: onClose)
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            copyToPasteboard(markdown)
                            copied = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(Self.copiedFeedbackDuration))
                                copied = false
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        }
                        .accessibilityLabel(L("拷贝原文", "Copy Source"))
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
