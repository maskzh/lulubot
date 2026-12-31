import LuluBotClient
import LuluBotCore
import SwiftUI

/// Markdown 正文内的独立图片块（Mac 与 iOS 共用）：支持本地/远程文件、http(s) 外链图片与图片制品
public struct InlineMarkdownImageView: View {
    public let alt: String
    public let url: URL
    public let pixelSize: CGSize?

    /// 异步解码时的最长边像素上限（兼顾清晰度与内存占用）
    private static let maxDecodePixelSize = 760

    @State private var localImage: MediaPlatformImage?
    @State private var artifactImage: MediaPlatformImage?
    @State private var isHovering = false
    @Environment(\.remoteFiles) private var remoteFiles
    @Environment(\.fileLocationActions) private var fileLocationActions
    @Environment(\.artifactURLResolver) private var artifactURLResolver
    @Environment(\.artifactMetaProvider) private var artifactMetaProvider
    @Environment(\.artifactServerId) private var artifactServerId

    public init(alt: String, url: URL, pixelSize: CGSize? = nil) {
        self.alt = alt
        self.url = url
        self.pixelSize = pixelSize
    }

    private var artifactReference: ArtifactReference? {
        ArtifactReference.parse(url)
    }

    private var artifactResolution: ArtifactInlineImageResolution? {
        guard let ref = artifactReference, let provider = artifactMetaProvider else { return nil }
        return ArtifactInlineImageResolver.resolve(reference: ref, meta: provider(ref.id))
    }

    private var resolvedArtifactURL: URL? {
        guard let resolution = artifactResolution else { return nil }
        return artifactURLResolver?(resolution.reference)
    }

    private var isArtifactMissing: Bool {
        artifactReference != nil && (artifactResolution == nil || resolvedArtifactURL == nil)
    }

    private var artifactExpectedDisplaySize: CGSize? {
        guard let pixelSize = artifactResolution?.pixelSize else { return nil }
        return DS.Layout.imageDisplaySize(pixelSize: pixelSize)
    }

    private var borderColor: Color {
        #if os(macOS)
        isHovering ? DS.Stroke.hoverBorder : DS.Stroke.subtleBorder
        #else
        DS.Stroke.subtleBorder
        #endif
    }

    private func resolvedDisplaySize(loadedImage: MediaPlatformImage?) -> CGSize? {
        let loadedPixelSize = loadedImage?.pixelSize
        if artifactReference != nil {
            if let expected = artifactExpectedDisplaySize { return expected }
            return ImageAttachmentGrid.resolvedSingleDisplaySize(
                premeasuredPixelSize: nil,
                cachedPixelSize: nil,
                loadedImagePixelSize: loadedPixelSize,
                maxWidth: DS.Layout.imageMaxWidth,
                maxHeight: DS.Layout.imageMaxHeight
            )
        }
        guard url.isFileURL else { return nil }
        return ImageAttachmentGrid.resolvedSingleDisplaySize(
            premeasuredPixelSize: pixelSize,
            cachedPixelSize: MediaMetadataCache.shared.cachedImageSize(for: url),
            loadedImagePixelSize: loadedPixelSize,
            maxWidth: DS.Layout.imageMaxWidth,
            maxHeight: DS.Layout.imageMaxHeight
        )
    }

    private func open() {
        MarkdownImageRendering.onOpen?(url, alt, resolvedArtifactURL, artifactServerId, remoteFiles)
    }

    public var body: some View {
        let _ = remoteFiles.revision
        let _ = MarkdownImageRendering.decodeRevision?()
        let isArtifact = artifactReference != nil
        let isRemoteWebImage = !isArtifact && !url.isFileURL
        let cachedFileImage = (!isArtifact && url.isFileURL)
            ? AttachmentThumbnails.cached(for: url, maxPixelSize: Self.maxDecodePixelSize, remoteFiles: remoteFiles)
            : nil
        let displayedImage = isArtifact ? (isArtifactMissing ? nil : artifactImage) : (localImage ?? cachedFileImage)
        let displaySize = resolvedDisplaySize(loadedImage: displayedImage)

        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            interactiveContent(
                isRemoteWebImage: isRemoteWebImage,
                displayedImage: displayedImage,
                displaySize: displaySize
            )

            if !alt.isEmpty {
                Text(alt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .task(id: "\(artifactServerId ?? "")|\(url.absoluteString)|\(artifactResolution?.reference.canonicalURLString ?? "missing")|\(resolvedArtifactURL?.absoluteString ?? "missing")") {
            if artifactReference != nil {
                artifactImage = nil
                guard !isArtifactMissing, let remote = resolvedArtifactURL, let serverId = artifactServerId else { return }
                if let cached = ArtifactMediaCache.cachedInlineImage(for: remote, serverId: serverId) {
                    guard !Task.isCancelled else { return }
                    artifactImage = Self.decodeImage(from: cached.data)
                } else if let loaded = await ArtifactMediaCache.loadInlineImage(for: remote, serverId: serverId) {
                    guard !Task.isCancelled else { return }
                    artifactImage = Self.decodeImage(from: loaded.data)
                }
            } else if url.isFileURL {
                if let cached = AttachmentThumbnails.cached(for: url, maxPixelSize: Self.maxDecodePixelSize, remoteFiles: remoteFiles) {
                    localImage = cached
                } else {
                    let loaded = await AttachmentThumbnails.load(for: url, maxPixelSize: Self.maxDecodePixelSize, remoteFiles: remoteFiles)
                    guard !Task.isCancelled else { return }
                    localImage = loaded
                }
            }
        }
    }

    @ViewBuilder
    private func interactiveContent(
        isRemoteWebImage: Bool,
        displayedImage: MediaPlatformImage?,
        displaySize: CGSize?
    ) -> some View {
        let base = imageBody(isRemoteWebImage: isRemoteWebImage, displayedImage: displayedImage, displaySize: displaySize)
        #if os(macOS)
        Button { open() } label: { base }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .nativeContextActions {
                var elements: [MenuElement] = [
                    .action(title: L("打开", "Open"), icon: .systemImage("arrow.up.forward.square")) {
                        open()
                    }
                ]
                if url.isFileURL, let reveal = fileLocationActions?.reveal {
                    elements.append(.action(title: L("在访达中显示", "Reveal in Finder"), icon: .systemImage("folder")) {
                        reveal(url)
                    })
                }
                return MenuModel(elements: elements)
            }
        #else
        base
            .contentShape(Rectangle())
            .onTapGesture { open() }
        #endif
    }

    @ViewBuilder
    private func imageBody(
        isRemoteWebImage: Bool,
        displayedImage: MediaPlatformImage?,
        displaySize: CGSize?
    ) -> some View {
        if isRemoteWebImage {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let img):
                    img.resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        .hairlineBorder(cornerRadius: DS.Radius.lg, color: borderColor)
                        .frame(maxWidth: DS.Layout.imageMaxWidth, maxHeight: DS.Layout.imageMaxHeight, alignment: .leading)
                case .failure:
                    placeholderView(isMissing: true, expectedSize: nil)
                default:
                    RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                        .fill(DS.Surface.placeholderFill)
                        .frame(maxWidth: DS.Layout.imageMaxWidth)
                        .frame(height: DS.Layout.imagePlaceholderHeight)
                        .overlay { ProgressView() }
                }
            }
        } else if let displayedImage {
            Image(mediaImage: displayedImage)
                .resizable()
                .scaledToFit()
                .frame(width: displaySize?.width, height: displaySize?.height)
                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                .hairlineBorder(cornerRadius: DS.Radius.lg, color: borderColor)
        } else {
            placeholderView(isMissing: isArtifactMissing, expectedSize: artifactReference != nil ? artifactExpectedDisplaySize : displaySize)
        }
    }

    @ViewBuilder
    private func placeholderView(isMissing: Bool, expectedSize: CGSize?) -> some View {
        let fallbackName = artifactReference != nil ? L("图片", "Image") : url.lastPathComponent
        let label = Label(
            fallbackName.isEmpty ? L("图片", "Image") : fallbackName,
            systemImage: isMissing ? "photo.badge.exclamationmark" : "photo"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .lineLimit(1)

        RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
            .fill(DS.Surface.placeholderFill)
            .frame(
                width: expectedSize?.width,
                height: expectedSize?.height ?? DS.Layout.imagePlaceholderHeight
            )
            .frame(maxWidth: expectedSize == nil ? DS.Layout.imageMaxWidth : nil)
            .overlay { label }
            .hairlineBorder(cornerRadius: DS.Radius.lg, color: borderColor)
    }

    private static func decodeImage(from data: Data) -> MediaPlatformImage? {
        #if canImport(UIKit)
        UIImage(data: data)
        #elseif canImport(AppKit)
        NSImage(data: data)
        #endif
    }
}
