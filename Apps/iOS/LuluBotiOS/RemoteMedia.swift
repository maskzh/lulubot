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
/// - 静态光栅图片走进程内 `InProcessImagePreviewController` + `PreviewImageCache`（零 QuickLook XPC 冷启动、零卸载关闭闪屏）
/// - 其他文件走 `.pageSheet` 模态的原生 `QLPreviewController`（不卸载底层对话页，彻底消除退场闪屏）
/// - 头像与内联图片全程走后台 ImageIO 降采样解码与有界内存缓存，主线程零磁盘 I/O
@MainActor
enum RemoteMedia {
    private static let decodeSignal = RemoteMediaDecodeSignal()
    /// 正在下载并解码的内联图片路径集合（避免同一路径并发重复启动任务）
    private static var loadingThumbnailPaths: Set<String> = []
    /// 当前系统 QuickLook 预览控制器代理（关闭回调自动清空）
    private static var activePreview: PreviewCoordinator?
    /// 远程非图片文件下载任务（连点新文件时取消旧下载，防止乱序弹出）
    private static var remoteQuickLookTask: Task<Void, Never>?
    /// 防止连点重复叠加弹出进程内图片查看器
    private static var isPresentingInProcessImage = false
    /// 提示回调（文件不存在、已清理或连接断开时弹 toast）
    static var onToast: ((String) -> Void)?
    /// 当前是否处于已连接状态（用于区分「连接已断开」与「文件不存在或已清理」）
    static var isConnected: () -> Bool = { true }

    /// 启动时注册到共享设计层
    static func register() {
        // 读 revision：远程文件下载或后台解码完成后重新渲染
        BotAvatarImages.load = { path in
            _ = RemoteFiles.shared.revision
            _ = decodeSignal.revision
            return cachedImage(at: path).map(Image.init(uiImage:))
        }
        MarkdownImageRendering.render = { alt, url, _ in
            AnyView(RemoteImageView(url: url, alt: alt))
        }
    }

    /// 供视图读取的解码版本号（配合 `RemoteFiles.shared.revision` 驱动异步解码完成刷新）
    static var decodeRevision: UInt64 {
        decodeSignal.revision
    }

    /// 仅从内存缓存读取已解码图片；未命中时在后台异步下载并按缩略图规格降采样解码（主线程零磁盘 I/O）
    static func cachedImage(at path: String, maxPixelSize: Int = PreviewImageCache.defaultThumbnailMaxPixelSize) -> UIImage? {
        if let local = RemoteFiles.shared.cached(path) {
            let localURL = URL(fileURLWithPath: local)
            if let hit = PreviewImageCache.shared.cachedImage(for: localURL, maxPixelSize: maxPixelSize) {
                return UIImage(cgImage: hit)
            }
            scheduleThumbnailDecode(remotePath: path, localURL: localURL, maxPixelSize: maxPixelSize)
            return nil
        }
        scheduleRemoteDownloadAndDecode(remotePath: path, maxPixelSize: maxPixelSize)
        return nil
    }

    /// 预览本机文件（如输入框暂存的待发送图片/文件）；若已被清理则弹 toast
    static func previewLocal(_ url: URL, displayName: String? = nil) {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .inProcessImage:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(missingFileMessage(displayName: name, isRemote: false))
                return
            }
            presentInProcessImage(sourceURL: url, localURL: url, isRemote: false, displayName: name)
        case .systemQuickLook:
            guard FileManager.default.fileExists(atPath: url.path) else {
                onToast?(missingFileMessage(displayName: name, isRemote: false))
                return
            }
            presentQuickLook(localURL: url)
        }
    }

    /// 下载并预览 server 上的文件；静态图片立即打开进程内查看器（零等待阻塞），其他文件下载后以无闪屏 sheet 弹出 QuickLook
    static func previewRemote(_ url: URL, displayName: String? = nil) async {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        switch MediaPreviewRouter.route(for: url) {
        case .externalURL:
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        case .inProcessImage:
            let cachedLocal = RemoteFiles.shared.cached(url.path).map { URL(fileURLWithPath: $0) }
            presentInProcessImage(sourceURL: url, localURL: cachedLocal, isRemote: true, displayName: name)
        case .systemQuickLook:
            if let cached = RemoteFiles.shared.cached(url.path),
               FileManager.default.fileExists(atPath: cached) {
                presentQuickLook(localURL: URL(fileURLWithPath: cached))
                return
            }
            remoteQuickLookTask?.cancel()
            let task = Task { @MainActor in
                if let local = await RemoteFiles.shared.fetch(url),
                   !Task.isCancelled,
                   FileManager.default.fileExists(atPath: local.path) {
                    presentQuickLook(localURL: local)
                    return
                }
                guard !Task.isCancelled else { return }
                onToast?(missingFileMessage(displayName: name, isRemote: true))
            }
            remoteQuickLookTask = task
            await task.value
        }
    }

    /// 缺失或断连时的统一提示文案
    static func missingFileMessage(displayName: String, isRemote: Bool) -> String {
        if isRemote && !isConnected() {
            return L("连接已断开，无法打开「\(displayName)」", "Disconnected, can't open \"\(displayName)\"")
        }
        return L("「\(displayName)」不存在或已清理", "\"\(displayName)\" no longer exists")
    }

    // MARK: - 后台缩略图解码

    private static func scheduleThumbnailDecode(remotePath: String, localURL: URL, maxPixelSize: Int) {
        let key = "\(remotePath)#\(maxPixelSize)"
        guard loadingThumbnailPaths.insert(key).inserted else { return }
        Task { @MainActor in
            defer { loadingThumbnailPaths.remove(key) }
            if await PreviewImageCache.shared.loadImage(for: localURL, maxPixelSize: maxPixelSize, priority: .utility) != nil {
                decodeSignal.revision &+= 1
            }
        }
    }

    private static func scheduleRemoteDownloadAndDecode(remotePath: String, maxPixelSize: Int) {
        let key = "\(remotePath)#\(maxPixelSize)"
        guard loadingThumbnailPaths.insert(key).inserted else { return }
        Task { @MainActor in
            defer { loadingThumbnailPaths.remove(key) }
            guard let local = await RemoteFiles.shared.fetch(URL(fileURLWithPath: remotePath)) else { return }
            if await PreviewImageCache.shared.loadImage(for: local, maxPixelSize: maxPixelSize, priority: .utility) != nil {
                decodeSignal.revision &+= 1
            }
        }
    }

    // MARK: - 预览控制器呈现（零卸载底层页面、零闪屏）

    private static func presentInProcessImage(
        sourceURL: URL,
        localURL: URL?,
        isRemote: Bool,
        displayName: String
    ) {
        guard !isPresentingInProcessImage, let presenter = topViewController() else { return }
        dismissActiveKeyboard()

        let maxPixelSize = screenPreviewMaxPixelSize(for: presenter)
        var initialImage: UIImage?
        var isFullResolution = false
        if let localURL,
           let cached = PreviewImageCache.shared.bestCachedImage(for: localURL, preferredMaxPixelSize: maxPixelSize) {
            initialImage = UIImage(cgImage: cached.image)
            isFullResolution = cached.isFullTarget
        }

        isPresentingInProcessImage = true
        let viewer = InProcessImagePreviewController(
            sourceURL: sourceURL,
            localURL: localURL,
            isRemote: isRemote,
            displayName: displayName,
            maxPixelSize: maxPixelSize,
            initialImage: initialImage,
            isFullResolution: isFullResolution,
            onError: { message in
                onToast?(message)
            },
            onDismissed: {
                isPresentingInProcessImage = false
            }
        )
        presenter.present(viewer, animated: false)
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

    /// 无法读取屏幕几何时的默认最长边（pt）
    private static let fallbackScreenLongestSide: CGFloat = 932
    /// 无法读取屏幕缩放倍率时的默认倍率
    private static let fallbackScreenScale: CGFloat = 3.0

    private static func screenPreviewMaxPixelSize(for viewController: UIViewController) -> Int {
        let screen = viewController.view.window?.windowScene?.screen
        let longestPt = screen.map { max($0.bounds.width, $0.bounds.height) } ?? fallbackScreenLongestSide
        let scale = screen?.scale ?? fallbackScreenScale
        let longestPx = Int((longestPt * scale).rounded(.up))
        return min(PreviewImageCache.defaultPreviewMaxPixelSize, max(PreviewImageCache.defaultThumbnailMaxPixelSize, longestPx))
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

/// server 上的图片：下载与后台解码完成前显示占位，点击走进程内无闪屏预览
struct RemoteImageView: View {
    let url: URL
    let alt: String

    var body: some View {
        // 读 revision：远程下载或后台解码完成后刷新
        let _ = RemoteFiles.shared.revision
        let _ = RemoteMedia.decodeRevision
        let image = url.isFileURL ? RemoteMedia.cachedImage(at: url.path) : nil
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
        .onTapGesture { Task { await RemoteMedia.previewRemote(url, displayName: alt.isEmpty ? nil : alt) } }
    }

    private func displaySize(of image: UIImage) -> CGSize {
        DS.Layout.imageDisplaySize(pixelSize: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale))
    }
}

/// 回复附件：图片直接显示，其余文件为可点开的文件行
struct RemoteAttachmentList: View {
    let items: [MediaReference]

    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Spacing.md) {
            ForEach(items) { item in
                if item.url.isFileURL {
                    switch item.kind {
                    case .image:
                        RemoteImageView(url: item.url, alt: item.title)
                    case .video:
                        VideoPreviewCard(item: item) { preview(item) }
                    case .audio:
                        AudioPlayerCard(item: item)
                    case .file, .url:
                        FileAttachmentCard(item: item) { preview(item) }
                    }
                } else {
                    // 网页链接交给系统打开
                    Button {
                        openURL(item.url)
                    } label: {
                        Label(item.title, systemImage: "link")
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
    }

    private func preview(_ item: MediaReference) {
        Task { await RemoteMedia.previewRemote(item.url, displayName: item.title) }
    }
}
