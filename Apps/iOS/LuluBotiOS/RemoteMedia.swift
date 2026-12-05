import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLook
import SwiftUI
import UIKit

/// iOS 端的远程文件展示：头像、Markdown 图片与回复附件都先经 RemoteFiles 从 server 下载到本机缓存
@MainActor
enum RemoteMedia {
    private static var images: [String: UIImage] = [:]

    /// 启动时注册到共享设计层
    static func register() {
        // 读 revision：远程文件下载完成后重新渲染
        BotAvatarImages.load = { path in
            RemoteFiles.shared.revision >= 0 ? cachedImage(at: path).map(Image.init(uiImage:)) : nil
        }
        MarkdownImageRendering.render = { alt, url, _ in
            AnyView(RemoteImageView(url: url, alt: alt))
        }
    }

    /// 已下载的图片；未下载时在后台下载并返回 nil
    static func cachedImage(at path: String) -> UIImage? {
        if let cached = images[path] { return cached }
        guard let local = RemoteFiles.shared.cached(path) else {
            Task { await RemoteFiles.shared.fetch(URL(fileURLWithPath: path)) }
            return nil
        }
        guard let loaded = UIImage(contentsOfFile: local) else { return nil }
        images[path] = loaded
        return loaded
    }
}

/// server 上的图片：下载完成前显示占位，点击从缩略图放大进入全屏预览
struct RemoteImageView: View {
    let url: URL
    let alt: String

    @State private var preview: ImagePreviewItem?
    @Namespace private var zoomNamespace

    var body: some View {
        // 读 revision：下载完成后刷新
        let image = RemoteFiles.shared.revision >= 0 && url.isFileURL ? RemoteMedia.cachedImage(at: url.path) : nil
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: displaySize(of: image).width, height: displaySize(of: image).height)
                    .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                    .fill(.fill.tertiary)
                    .frame(maxWidth: DS.Layout.imageMaxWidth)
                    .frame(height: DS.Layout.imagePlaceholderHeight)
                    .overlay {
                        Label(alt.isEmpty ? url.lastPathComponent : alt, systemImage: "photo")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .contentShape(Rectangle())
        .matchedTransitionSource(id: url, in: zoomNamespace)
        .onTapGesture {
            Task {
                guard let local = await RemoteFiles.shared.fetch(url), let image = UIImage(contentsOfFile: local.path) else { return }
                preview = ImagePreviewItem(url: local, image: image)
            }
        }
        .fullScreenCover(item: $preview) { item in
            ImagePreview(item: item)
                .navigationTransition(.zoom(sourceID: url, in: zoomNamespace))
        }
    }

    private func displaySize(of image: UIImage) -> CGSize {
        DS.Layout.imageDisplaySize(pixelSize: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale))
    }
}

/// 回复附件：图片直接显示，其余文件为可点开的文件行
struct RemoteAttachmentList: View {
    let items: [MediaReference]

    @State private var previewURL: URL?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            ForEach(items) { item in
                if item.kind == .image, item.url.isFileURL {
                    RemoteImageView(url: item.url, alt: item.title)
                } else {
                    Button {
                        guard item.url.isFileURL else { return openURL(item.url) }
                        Task { previewURL = await RemoteFiles.shared.fetch(item.url) }
                    } label: {
                        Label(item.title, systemImage: symbol(for: item.kind))
                            .font(.subheadline)
                            .lineLimit(1)
                            .padding(.horizontal, DS.Spacing.xl)
                            .padding(.vertical, DS.Spacing.md)
                            .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .quickLookPreview($previewURL)
    }

    private func symbol(for kind: ContextAttachment.Kind) -> String {
        switch kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .url: "link"
        case .file: "doc"
        }
    }
}
