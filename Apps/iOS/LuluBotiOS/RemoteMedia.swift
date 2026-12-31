import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import QuickLook
import SwiftUI
import UIKit

/// 后台解码完成时的观察信号（只驱动图片占位刷新，不持有位图本身）
@MainActor
@Observable
private final class RemoteMediaDecodeSignal {
    var revision: UInt64 = 0
}

/// iOS 端的远程文件展示与统一媒体预览：
/// - 按 `MediaPreviewRouter` 分派：外链交由系统打开，Markdown 走 `.pageSheet` 原生 `MarkdownFilePreviewSheet`（超大或非 UTF-8 回退 QuickLook），图片走 `.pageSheet` 原生多图预览 `ImageFilePreviewSheet`，超大文本走系统分享，其余文件走 `.pageSheet` 模态原生 `QLPreviewController`（不卸载底层对话页，消除退场闪屏）
/// - 头像与内联图片全程走后台 ImageIO 降采样解码与有界内存缓存，主线程零磁盘 I/O
@MainActor
enum RemoteMedia {
    private static let decodeSignal = RemoteMediaDecodeSignal()
    /// 未注入连接环境时的本机模式兜底实例
    static let fallbackRemoteFiles = RemoteFiles()
    /// 正在下载并解码的内联图片路径集合（避免同一路径并发重复启动任务）
    private static var loadingThumbnailPaths: Set<String> = []
    /// 当前系统 QuickLook 预览控制器代理（关闭回调自动清空）
    private static var activePreview: PreviewCoordinator?
    /// 提示回调（按 RemoteFiles 实例精确匹配所属连接）
    static var onToast: ((RemoteFiles?, String) -> Void)?
    /// 指定连接是否处于已连接状态（按 RemoteFiles 实例精确匹配）
    static var isConnected: (RemoteFiles?) -> Bool = { _ in true }

    /// 启动时注册到共享设计层（全部优先走按连接隔离的 RemoteFiles 实例，绝不混用全局单例）
    static func register() {
        BotAvatarImages.loadForFiles = { path, remoteFiles in
            _ = remoteFiles.revision
            _ = decodeSignal.revision
            return cachedImage(at: path, remoteFiles: remoteFiles).map(Image.init(uiImage:))
        }
        BotAvatarImages.load = { path in
            BotAvatarImages.loadForFiles?(path, fallbackRemoteFiles)
        }
        AttachmentThumbnails.cachedForFiles = { url, remoteFiles in
            guard let local = remoteFiles.cached(url.path) else { return nil }
            return PreviewImageCache.shared.cachedImage(for: URL(fileURLWithPath: local), maxPixelSize: PreviewImageCache.defaultThumbnailMaxPixelSize).map(UIImage.init(cgImage:))
        }
        AttachmentThumbnails.cached = { url in
            AttachmentThumbnails.cachedForFiles?(url, fallbackRemoteFiles)
        }
        AttachmentThumbnails.loadForFiles = { url, maxPixelSize, remoteFiles in
            guard let local = await remoteFiles.fetch(url) else { return nil }
            return await PreviewImageCache.shared.loadImage(for: local, maxPixelSize: maxPixelSize, priority: .utility).map(UIImage.init(cgImage:))
        }
        AttachmentThumbnails.load = { url, maxPixelSize in
            await AttachmentThumbnails.loadForFiles?(url, maxPixelSize, fallbackRemoteFiles)
        }
        MarkdownImageRendering.render = { alt, url, pixelSize in
            AnyView(RemoteImageView(url: url, alt: alt, premeasuredPixelSize: pixelSize))
        }
    }

    /// 供视图读取的解码版本号（配合 `remoteFiles.revision` 驱动异步解码完成刷新）
    static var decodeRevision: UInt64 {
        decodeSignal.revision
    }

    /// 仅从内存缓存读取已解码图片；未命中时在后台异步下载并按缩略图规格降采样解码（主线程零磁盘 I/O）
    static func cachedImage(
        at path: String,
        remoteFiles: RemoteFiles = fallbackRemoteFiles,
        maxPixelSize: Int = PreviewImageCache.defaultThumbnailMaxPixelSize
    ) -> UIImage? {
        if let local = remoteFiles.cached(path) {
            let localURL = URL(fileURLWithPath: local)
            if let hit = PreviewImageCache.shared.cachedImage(for: localURL, maxPixelSize: maxPixelSize) {
                return UIImage(cgImage: hit)
            }
            scheduleThumbnailDecode(remotePath: path, localURL: localURL, remoteFiles: remoteFiles, maxPixelSize: maxPixelSize)
            return nil
        }
        scheduleRemoteDownloadAndDecode(remotePath: path, remoteFiles: remoteFiles, maxPixelSize: maxPixelSize)
        return nil
    }

    /// 预览本机文件（如输入框暂存的待发送图片/文件）；若已被清理则弹 toast
    static func previewLocal(_ url: URL, displayName: String? = nil) {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .markdownPreview:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(nil, missingFileMessage(displayName: name, isRemote: false))
                return
            }
            Task { await presentMarkdownOrFallback(localURL: url, title: name) }
        case .imagePreview:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(nil, missingFileMessage(displayName: name, isRemote: false))
                return
            }
            presentImagePreview(items: [ImagePreviewItem(url: url, title: name)], startIndex: 0)
        case .systemShare:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(nil, missingFileMessage(displayName: name, isRemote: false))
                return
            }
            presentShareSheet(localURL: url)
        case .systemQuickLook:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(nil, missingFileMessage(displayName: name, isRemote: false))
                return
            }
            presentQuickLook(localURL: url)
        }
    }

    /// 下载并预览 server 上的文件：按类型分派至外链打开、原生 Markdown 预览、多图预览、系统分享或无闪屏 QuickLook
    static func previewRemote(_ url: URL, displayName: String? = nil, remoteFiles: RemoteFiles = fallbackRemoteFiles) async {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .markdownPreview:
            switch await remoteFiles.fetchForPresentation(url, displayName: name) {
            case .ready(let local):
                await presentMarkdownOrFallback(localURL: local, title: name, remoteFiles: remoteFiles)
            case .cancelled:
                break
            case .failed:
                onToast?(remoteFiles, missingFileMessage(displayName: name, isRemote: true, remoteFiles: remoteFiles))
            }
        case .imagePreview:
            presentImagePreview(items: [ImagePreviewItem(url: url, title: name)], startIndex: 0, remoteFiles: remoteFiles)
        case .systemShare, .systemQuickLook:
            switch await remoteFiles.fetchForPresentation(url, displayName: name) {
            case .ready(let local):
                // 下载到本地后才能拿到真实大小：文本类文件超过 1 MiB 改走系统分享，其余走系统 Quick Look
                if MediaPreviewRouter.route(for: local) == .systemShare {
                    presentShareSheet(localURL: local)
                } else {
                    presentQuickLook(localURL: local)
                }
            case .cancelled:
                break
            case .failed:
                onToast?(remoteFiles, missingFileMessage(displayName: name, isRemote: true, remoteFiles: remoteFiles))
            }
        }
    }

    /// 打开图片预览（支持多张左右翻页与下滑关闭）；远程图片由预览页按需下载到本地缓存并后台解码
    static func presentImagePreview(items: [ImagePreviewItem], startIndex: Int = 0, remoteFiles: RemoteFiles = fallbackRemoteFiles) {
        guard !items.isEmpty, let presenter = topViewController() else { return }
        dismissActiveKeyboard()
        let clampedIndex = min(max(startIndex, 0), items.count - 1)
        let zoomTracker = ImagePreviewZoomTracker()
        let sheet = ImageFilePreviewSheet(
            items: items,
            initialIndex: clampedIndex,
            remoteFiles: remoteFiles,
            zoomTracker: zoomTracker,
            onClose: { [weak presenter] in
                presenter?.dismiss(animated: true)
            }
        )
        let host = ImagePreviewHostingController(rootView: sheet, zoomTracker: zoomTracker)
        host.modalPresentationStyle = .pageSheet
        host.sheetPresentationController?.prefersGrabberVisible = true
        presenter.present(host, animated: true)
    }

    /// 后台解码预览用的大图：先把本地 / HTTP 内容文件取到本地缓存，再按全屏预览规格降采样解码
    static func loadFullImage(url: URL, remoteFiles: RemoteFiles, serverId: String? = nil) async -> (image: UIImage, localURL: URL)? {
        let localURL: URL
        if url.isFileURL {
            guard let fetched = await remoteFiles.fetch(url) else { return nil }
            localURL = fetched
        } else {
            guard let serverId, let fetched = await ArtifactMediaCache.localURL(for: url, serverId: serverId) else { return nil }
            localURL = fetched
        }
        guard !Task.isCancelled else { return nil }
        guard let cgImage = await PreviewImageCache.shared.loadImage(
            for: localURL,
            maxPixelSize: PreviewImageCache.defaultPreviewMaxPixelSize,
            priority: .userInitiated
        ) else { return nil }
        return (UIImage(cgImage: cgImage), localURL)
    }

    /// 缺失或断连时的统一提示文案
    static func missingFileMessage(displayName: String, isRemote: Bool, remoteFiles: RemoteFiles? = nil) -> String {
        if isRemote && !isConnected(remoteFiles) {
            return L("连接已断开，无法打开「\(displayName)」", "Disconnected, can't open \"\(displayName)\"")
        }
        return L("「\(displayName)」不存在或已清理", "\"\(displayName)\" no longer exists")
    }

    // MARK: - 后台缩略图解码

    private static func scheduleThumbnailDecode(remotePath: String, localURL: URL, remoteFiles: RemoteFiles, maxPixelSize: Int) {
        let key = "\(ObjectIdentifier(remoteFiles))|\(remotePath)#\(maxPixelSize)"
        guard loadingThumbnailPaths.insert(key).inserted else { return }
        Task { @MainActor in
            defer { loadingThumbnailPaths.remove(key) }
            if await PreviewImageCache.shared.loadImage(for: localURL, maxPixelSize: maxPixelSize, priority: .utility) != nil {
                decodeSignal.revision &+= 1
            }
        }
    }

    private static func scheduleRemoteDownloadAndDecode(remotePath: String, remoteFiles: RemoteFiles, maxPixelSize: Int) {
        let key = "\(ObjectIdentifier(remoteFiles))|\(remotePath)#\(maxPixelSize)"
        guard loadingThumbnailPaths.insert(key).inserted else { return }
        Task { @MainActor in
            defer { loadingThumbnailPaths.remove(key) }
            guard let local = await remoteFiles.fetch(URL(fileURLWithPath: remotePath)) else { return }
            if await PreviewImageCache.shared.loadImage(for: local, maxPixelSize: maxPixelSize, priority: .utility) != nil {
                decodeSignal.revision &+= 1
            }
        }
    }

    // MARK: - 预览控制器呈现（零卸载底层页面、零闪屏）

    /// 后台读取并按块预分片 Markdown 正文，以 `.pageSheet` 弹出原生 MarkdownView 预览；超大或非 UTF-8 自动回退 QuickLook
    private static func presentMarkdownOrFallback(localURL: URL, title: String, remoteFiles: RemoteFiles = fallbackRemoteFiles) async {
        let homeDirectory = remoteFiles.homeDirectory
        let prepared: (text: String, segments: [MarkdownSegment])? = await Task.detached(priority: .userInitiated) {
            guard let text = MediaPreviewRouter.loadMarkdownPreviewText(at: localURL) else { return nil }
            let segments = MarkdownDocument.previewSegments(text, homeDirectory: homeDirectory)
            return (text, segments)
        }.value
        guard let prepared else {
            presentQuickLook(localURL: localURL)
            return
        }
        guard let presenter = topViewController() else { return }
        dismissActiveKeyboard()
        let sheet = MarkdownFilePreviewSheet(
            title: title,
            markdown: prepared.text,
            segments: prepared.segments,
            fileURL: localURL,
            onOpenURL: { targetURL in
                if targetURL.isFileURL {
                    Task { await previewRemote(targetURL, remoteFiles: remoteFiles) }
                } else {
                    UIApplication.shared.open(targetURL, options: [:], completionHandler: nil)
                }
            },
            onClose: { [weak presenter] in
                presenter?.dismiss(animated: true)
            }
        )
        .environment(\.remoteFiles, remoteFiles)
        let host = UIHostingController(rootView: sheet)
        host.modalPresentationStyle = .pageSheet
        host.sheetPresentationController?.prefersGrabberVisible = true
        presenter.present(host, animated: true)
    }

    /// 以系统分享面板打开文本类文件（可存储到文件或用其他应用打开，不在应用内自建预览）
    private static func presentShareSheet(localURL: URL) {
        guard let presenter = topViewController() else { return }
        dismissActiveKeyboard()
        let controller = UIActivityViewController(activityItems: [localURL], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(controller, animated: true)
    }

    /// 以 `.pageSheet` 弹出原生 `QLPreviewController`，避免默认 `.fullScreen` 卸载底层聊天页引起关闭闪屏
    private static func presentQuickLook(localURL: URL) {
        guard let presenter = topViewController() else { return }
        dismissActiveKeyboard()
        let coordinator = PreviewCoordinator(url: localURL) {
            activePreview = nil
        }
        activePreview = coordinator
        let controller = QLPreviewController()
        controller.modalPresentationStyle = .pageSheet
        controller.dataSource = coordinator
        controller.delegate = coordinator
        presenter.present(controller, animated: true)
    }

    /// 弹出预览前温和收起键盘，防止键盘窗口压在预览层之上，并消除关闭预览时的键盘反弹跳变
    private static func dismissActiveKeyboard() {
        keyWindow()?.endEditing(true)
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
    }

    private static func topViewController() -> UIViewController? {
        var current = keyWindow()?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }

    private final class PreviewCoordinator: NSObject, QLPreviewControllerDataSource, @MainActor QLPreviewControllerDelegate {
        let url: URL
        let onDismiss: @MainActor () -> Void

        init(url: URL, onDismiss: @escaping @MainActor () -> Void) {
            self.url = url
            self.onDismiss = onDismiss
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            onDismiss()
        }
    }
}

/// server 上的图片 / 制品图片：下载与 600px 后台缩略图解码完成前显示固定高度占位，点击走进程内无闪屏预览
struct RemoteImageView: View {
    let url: URL
    let alt: String
    var premeasuredPixelSize: CGSize? = nil
    @Environment(\.remoteFiles) private var remoteFiles
    @Environment(\.artifactURLResolver) private var artifactURLResolver
    @Environment(\.artifactMetaProvider) private var artifactMetaProvider
    @Environment(\.artifactServerId) private var artifactServerId
    @State private var artifactImage: UIImage?

    /// 制品引用（仅 `artifact://` 有值）
    private var artifactReference: ArtifactReference? {
        ArtifactReference.parse(url)
    }

    /// 由镜像元数据驱动的内联图目标引用与版本信息（meta 缺失或版本不存在时为 nil）
    private var artifactResolution: ArtifactInlineImageResolution? {
        guard let ref = artifactReference, let provider = artifactMetaProvider else { return nil }
        return ArtifactInlineImageResolver.resolve(reference: ref, meta: provider(ref.id))
    }

    /// 按当前会话所属连接解析的制品 HTTP 地址（由目标版本入口文件驱动）
    private var resolvedArtifactURL: URL? {
        guard let resolution = artifactResolution else { return nil }
        return artifactURLResolver?(resolution.reference)
    }

    /// 制品已删除 / 元数据缺失 / 目标版本不存在时为 true，应停止加载并展示缺失占位
    private var isArtifactMissing: Bool {
        artifactReference != nil && (artifactResolution == nil || resolvedArtifactURL == nil)
    }

    /// 已知宽高时按 fitSize 等比计算占位与展示尺寸，加载前即锁定行高
    private var artifactExpectedDisplaySize: CGSize? {
        guard let pixelSize = artifactResolution?.pixelSize else { return nil }
        return DS.Layout.imageDisplaySize(pixelSize: pixelSize)
    }

    var body: some View {
        // 读 revision：远程下载或后台解码完成后刷新
        let _ = remoteFiles.revision
        let _ = RemoteMedia.decodeRevision
        let isArtifact = artifactReference != nil
        let isRemoteWebImage = !isArtifact && !url.isFileURL
        let localImage = (!isArtifact && url.isFileURL)
            ? RemoteMedia.cachedImage(at: url.path, remoteFiles: remoteFiles)
            : nil
        let image = isArtifact ? (isArtifactMissing ? nil : artifactImage) : localImage
        VStack(alignment: .leading, spacing: DS.Spacing.xs) {
            Group {
                if isRemoteWebImage {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                                .hairlineBorder(cornerRadius: DS.Radius.lg, color: DS.Stroke.subtleBorder)
                                .frame(maxWidth: DS.Layout.imageMaxWidth, maxHeight: DS.Layout.imageMaxHeight, alignment: .leading)
                        case .failure:
                            placeholderView(isMissing: true)
                        default:
                            RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                                .fill(.fill.tertiary)
                                .frame(maxWidth: DS.Layout.imageMaxWidth)
                                .frame(height: DS.Layout.imagePlaceholderHeight)
                                .overlay { ProgressView() }
                        }
                    }
                } else if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: displaySize(of: image).width, height: displaySize(of: image).height)
                        .clipShape(RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous))
                        .hairlineBorder(cornerRadius: DS.Radius.lg, color: DS.Stroke.subtleBorder)
                } else {
                    placeholderView(isMissing: isArtifactMissing)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { openImage() }

            if !alt.isEmpty {
                Text(alt)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .task(id: "\(artifactServerId ?? "")|\(url.absoluteString)|\(artifactResolution?.reference.canonicalURLString ?? "missing")|\(resolvedArtifactURL?.absoluteString ?? "missing")") {
            guard artifactReference != nil else { return }
            artifactImage = nil
            guard !isArtifactMissing, let remote = resolvedArtifactURL, let serverId = artifactServerId else { return }
            if let cached = ArtifactMediaCache.cachedInlineImage(for: remote, serverId: serverId) {
                guard !Task.isCancelled else { return }
                artifactImage = UIImage(data: cached.data)
            } else if let loaded = await ArtifactMediaCache.loadInlineImage(for: remote, serverId: serverId) {
                guard !Task.isCancelled else { return }
                artifactImage = UIImage(data: loaded.data)
            }
        }
    }

    /// 加载中 / 元数据缺失占位：已知宽高按 fitSize 等比占位，未知或缺失时固定高度占位保持行高稳定
    @ViewBuilder
    private func placeholderView(isMissing: Bool) -> some View {
        let fallbackName = artifactReference != nil ? L("图片", "Image") : url.lastPathComponent
        let label = Label(
            fallbackName.isEmpty ? L("图片", "Image") : fallbackName,
            systemImage: isMissing ? "photo.badge.exclamationmark" : "photo"
        )
        .font(.subheadline)
        .foregroundStyle(.secondary)

        if let size = artifactExpectedDisplaySize {
            RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                .fill(.fill.tertiary)
                .frame(width: size.width, height: size.height)
                .overlay { label }
        } else {
            RoundedRectangle(cornerRadius: DS.Radius.lg, style: .continuous)
                .fill(.fill.tertiary)
                .frame(maxWidth: DS.Layout.imageMaxWidth)
                .frame(height: DS.Layout.imagePlaceholderHeight)
                .overlay { label }
        }
    }

    /// 点击图片：制品走原生图片预览，其余沿用远程文件预览
    private func openImage() {
        if artifactReference != nil {
            guard let remote = resolvedArtifactURL, let serverId = artifactServerId else { return }
            let title = alt.isEmpty ? "" : alt
            RemoteMedia.presentImagePreview(
                items: [ImagePreviewItem(id: remote.absoluteString, url: remote, title: title, serverId: serverId)],
                startIndex: 0,
                remoteFiles: remoteFiles
            )
            return
        }
        Task { await RemoteMedia.previewRemote(url, displayName: alt.isEmpty ? nil : alt, remoteFiles: remoteFiles) }
    }

    private func displaySize(of image: UIImage) -> CGSize {
        if artifactReference != nil, let expected = artifactExpectedDisplaySize {
            return expected
        }
        if let premeasuredPixelSize, premeasuredPixelSize.width > 0, premeasuredPixelSize.height > 0 {
            return DS.Layout.imageDisplaySize(pixelSize: premeasuredPixelSize)
        }
        return DS.Layout.imageDisplaySize(pixelSize: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale))
    }
}

/// 回复附件：图片直接显示，其余文件单行横向滚动展示，网页链接交给系统打开
struct RemoteAttachmentList: View {
    let allItems: [MediaReference]
    var fileSubtitles: [String: String] = [:]

    @Environment(\.remoteFiles) private var remoteFiles

    /// 去掉 server 上已不存在的文件（与 Mac 过滤本机已删文件一致）
    private var items: [MediaReference] {
        allItems.filter { !$0.url.isFileURL || !remoteFiles.missingPaths.contains($0.url.path) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            // 图片与 Mac 一致：单图按比例显示，多图方形缩略图换行排列
            let images = items.filter { $0.kind == .image && $0.url.isFileURL }
            let files = items.filter { $0.kind != .image && $0.url.isFileURL }
            let links = items.filter { !$0.url.isFileURL }
            if !images.isEmpty {
                ImageAttachmentGrid(items: images) { item in
                    previewImages(images, selected: item)
                }
            }
            if !files.isEmpty {
                FileAttachmentList(items: files, subtitles: fileSubtitles, edgeBleed: DS.Spacing.xxl) { preview($0) }
            }
            if !links.isEmpty {
                URLAttachmentList(items: links)
            }
        }
        .task(id: allItems.map(\.url)) {
            for item in allItems where item.url.isFileURL {
                await remoteFiles.probe(item.url.path)
            }
        }
    }

    private func preview(_ item: MediaReference) {
        Task { await RemoteMedia.previewRemote(item.url, displayName: item.title, remoteFiles: remoteFiles) }
    }

    private func previewImages(_ images: [MediaReference], selected: MediaReference) {
        let previewItems = images.map { ImagePreviewItem(id: $0.id, url: $0.url, title: $0.title) }
        let startIndex = images.firstIndex(where: { $0.id == selected.id }) ?? 0
        RemoteMedia.presentImagePreview(items: previewItems, startIndex: startIndex, remoteFiles: remoteFiles)
    }
}
