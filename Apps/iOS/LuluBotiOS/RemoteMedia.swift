import LuluBotClient
import LuluBotCore
import LuluBotDesign
import QuickLook
import SwiftUI
import UIKit

/// iOS 端的远程文件展示与原生 Quick Look 预览：头像、Markdown 图片、消息胶囊与回复附件统一走这里，
/// 下载失败或文件已被清理时通过 `onMessage` 弹 toast 提示（对齐 Mac 端的缺失提示）
@MainActor
enum RemoteMedia {
    private static var images: [String: UIImage] = [:]
    /// 当前预览控制器代理（持有当前文件 URL，关闭后覆盖）
    private static var activePreview: PreviewCoordinator?
    /// 提示回调（文件不存在、已清理或连接断开时弹 toast）
    static var onToast: ((String) -> Void)?
    /// 当前是否处于已连接状态（用于区分「连接已断开」与「文件不存在或已清理」）
    static var isConnected: () -> Bool = { true }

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

    /// 预览本机文件（如输入框暂存的待发送图片/文件）；若已被清理则弹 toast
    static func previewLocal(_ url: URL, displayName: String? = nil) {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        guard FileManager.default.fileExists(atPath: url.path) else {
            onToast?(L("「\(name)」不存在或已清理", "\"\(name)\" no longer exists"))
            return
        }
        presentQuickLook(localURL: url)
    }

    /// 下载并预览 server 上的文件；下载失败或已被清理时给出明确 toast
    static func previewRemote(_ url: URL, displayName: String? = nil) async {
        let name = displayName ?? (url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
        if let local = await RemoteFiles.shared.fetch(url),
           FileManager.default.fileExists(atPath: local.path) {
            presentQuickLook(localURL: local)
            return
        }
        if !isConnected() {
            onToast?(L("连接已断开，无法打开「\(name)」", "Disconnected, can't open \"\(name)\""))
        } else {
            onToast?(L("「\(name)」不存在或已清理", "\"\(name)\" no longer exists"))
        }
    }

    /// 直接从当前最顶层 UIViewController 弹出原生 QLPreviewController（不依赖 SwiftUI .quickLookPreview 修饰器层级）
    private static func presentQuickLook(localURL: URL) {
        guard let presenter = topViewController() else { return }
        let coordinator = PreviewCoordinator(url: localURL)
        activePreview = coordinator
        let controller = QLPreviewController()
        controller.dataSource = coordinator
        presenter.present(controller, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let keyWindow = scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? scenes.first?.windows.first
        var current = keyWindow?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }

    private final class PreviewCoordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            url as NSURL
        }
    }
}

/// server 上的图片：下载完成前显示占位，点击用原生快速查看打开
struct RemoteImageView: View {
    let url: URL
    let alt: String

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
                if item.kind == .image, item.url.isFileURL {
                    RemoteImageView(url: item.url, alt: item.title)
                } else {
                    Button {
                        guard item.url.isFileURL else { return openURL(item.url) }
                        Task { await RemoteMedia.previewRemote(item.url, displayName: item.title) }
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
