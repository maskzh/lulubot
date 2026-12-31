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
/// - 按 `MediaPreviewRouter` 分派：外链交由系统打开，Markdown 走 `.pageSheet` 原生 `MarkdownFilePreviewSheet`（超大或非 UTF-8 回退 QuickLook），图片与其余文件走 `.overFullScreen` 全屏原生 `QLPreviewController`（不卸载底层对话页，消除退场闪屏）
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
    /// 当前展示中的系统 QuickLook 控制器（兄弟图片后台下载完成后刷新）
    private static weak var activePreviewController: QLPreviewController?
    /// 上一次未完成的图片预览打开任务（快速连点时取消，避免弹出两次）
    private static var imagePreviewOpenTask: Task<Void, Never>?
    /// 图片预览中后台下载兄弟图片的任务集合
    private static var imagePreviewSiblingTasks: [Task<Void, Never>] = []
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
        MarkdownImageRendering.decodeRevision = { decodeSignal.revision }
        MarkdownImageRendering.onOpen = { url, alt, artifactURL, serverId, remoteFiles in
            if let artifactURL, let serverId {
                presentImagePreview(
                    items: [ImagePreviewItem(id: artifactURL.absoluteString, url: artifactURL, title: alt, serverId: serverId)],
                    startIndex: 0,
                    remoteFiles: remoteFiles
                )
                return
            }
            Task { await previewRemote(url, displayName: alt.isEmpty ? nil : alt, remoteFiles: remoteFiles) }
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

    /// 打开图片预览：系统 Quick Look 原生支持缩放、翻页、分享与标记；目标图先落本地缓存，兄弟图后台补齐并刷新
    static func presentImagePreview(items: [ImagePreviewItem], startIndex: Int = 0, remoteFiles: RemoteFiles = fallbackRemoteFiles) {
        guard !items.isEmpty else { return }
        imagePreviewOpenTask?.cancel()
        imagePreviewSiblingTasks.forEach { $0.cancel() }
        imagePreviewSiblingTasks.removeAll()
        let clampedIndex = min(max(startIndex, 0), items.count - 1)
        let target = items[clampedIndex]
        let quickLookItems = items.map { QuickLookItem(title: $0.title) }
        // 兄弟图片已命中本地缓存的先填入，避免翻页时等待下载
        for (index, item) in items.enumerated() where index != clampedIndex {
            quickLookItems[index].previewItemURL = cachedImageLocalURL(for: item, remoteFiles: remoteFiles)
        }
        imagePreviewOpenTask = Task { @MainActor in
            guard let localURL = await resolveImageLocalURL(for: target, remoteFiles: remoteFiles) else {
                guard !Task.isCancelled else { return }
                onToast?(remoteFiles, missingFileMessage(displayName: imageDisplayName(target), isRemote: remoteFiles.isRemote, remoteFiles: remoteFiles))
                return
            }
            guard !Task.isCancelled else { return }
            quickLookItems[clampedIndex].previewItemURL = localURL
            presentQuickLook(items: quickLookItems, startIndex: clampedIndex)
            downloadRemainingImages(quickLookItems, items: items, remoteFiles: remoteFiles)
        }
    }

    /// 把图片解析为本地缓存文件：本机 / 远程附件走 RemoteFiles，HTTP 制品走 ArtifactMediaCache（命中缓存即刻返回）
    private static func resolveImageLocalURL(for item: ImagePreviewItem, remoteFiles: RemoteFiles) async -> URL? {
        if item.url.isFileURL {
            guard let fetched = await remoteFiles.fetch(item.url),
                  FileManager.default.fileExists(atPath: fetched.path) else { return nil }
            return fetched
        }
        guard let serverId = item.serverId else { return nil }
        return await ArtifactMediaCache.localURL(for: item.url, serverId: serverId)
    }

    /// 仅当图片已命中本地缓存时同步返回本地文件，未命中返回 nil
    private static func cachedImageLocalURL(for item: ImagePreviewItem, remoteFiles: RemoteFiles) -> URL? {
        if item.url.isFileURL {
            guard let cachedPath = remoteFiles.cached(item.url.path),
                  FileManager.default.fileExists(atPath: cachedPath) else { return nil }
            return URL(fileURLWithPath: cachedPath)
        }
        guard let serverId = item.serverId else { return nil }
        let local = ArtifactMediaCache.cachedLocalURL(for: item.url, serverId: serverId)
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    /// 后台并发下载尚未就绪的兄弟图片，每完成一张刷新一次系统预览
    private static func downloadRemainingImages(_ quickLookItems: [QuickLookItem], items: [ImagePreviewItem], remoteFiles: RemoteFiles) {
        for (index, item) in items.enumerated() where quickLookItems[index].previewItemURL == nil {
            imagePreviewSiblingTasks.append(Task { @MainActor in
                guard !Task.isCancelled,
                      let localURL = await resolveImageLocalURL(for: item, remoteFiles: remoteFiles),
                      !Task.isCancelled else { return }
                quickLookItems[index].previewItemURL = localURL
                if let controller = activePreviewController, controller.presentingViewController != nil {
                    controller.reloadData()
                }
            })
        }
    }

    /// 图片展示名称：优先标题，缺省回退文件名
    private static func imageDisplayName(_ item: ImagePreviewItem) -> String {
        let trimmed = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return item.url.lastPathComponent.isEmpty ? L("图片", "Image") : item.url.lastPathComponent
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
    static func presentShareSheet(localURL: URL) {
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

    /// 以 `.overFullScreen` 全屏弹出单文件原生 `QLPreviewController`
    private static func presentQuickLook(localURL: URL) {
        presentQuickLook(items: [QuickLookItem(url: localURL)])
    }

    /// 以 `.overFullScreen` 全屏弹出原生 `QLPreviewController`（支持多条目与起始下标），既全屏展示又不卸载底层聊天页避免关闭闪屏
    private static func presentQuickLook(items: [QuickLookItem], startIndex: Int = 0) {
        guard !items.isEmpty, let presenter = topViewController() else { return }
        dismissActiveKeyboard()
        let coordinator = PreviewCoordinator(items: items) {
            activePreview = nil
            activePreviewController = nil
        }
        activePreview = coordinator
        let controller = QLPreviewController()
        controller.modalPresentationStyle = .overFullScreen
        controller.dataSource = coordinator
        controller.delegate = coordinator
        controller.currentPreviewItemIndex = min(max(startIndex, 0), items.count - 1)
        activePreviewController = controller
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
        let items: [QuickLookItem]
        let onDismiss: @MainActor () -> Void

        init(items: [QuickLookItem], onDismiss: @escaping @MainActor () -> Void) {
            self.items = items
            self.onDismiss = onDismiss
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { items.count }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            items[index]
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) {
            onDismiss()
        }
    }
}

/// 图片预览条目（本机 / 远程附件与 HTTP 制品共用）
struct ImagePreviewItem {
    let id: String
    let url: URL
    let title: String
    /// 制品远程图片所属服务器稳定 ID，用于缓存分区；本机文件预览为 nil
    let serverId: String?

    init(id: String? = nil, url: URL, title: String, serverId: String? = nil) {
        self.id = id ?? url.absoluteString
        self.url = url
        self.title = title
        self.serverId = serverId
    }
}

/// 系统 Quick Look 条目：url 可在后台下载完成后原地更新，供多图预览逐张刷新
final class QuickLookItem: NSObject, QLPreviewItem {
    var previewItemURL: URL?
    var previewItemTitle: String?

    init(url: URL? = nil, title: String? = nil) {
        self.previewItemURL = url
        self.previewItemTitle = title
    }
}

/// 回复附件：图片直接显示，其余文件单行横向滚动展示，网页链接交给系统打开
struct RemoteAttachmentList: View {
    let allItems: [MediaReference]
    var imagePixelSizes: [String: CGSize] = [:]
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
                ImageAttachmentGrid(items: images, pixelSizes: imagePixelSizes) { item in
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
