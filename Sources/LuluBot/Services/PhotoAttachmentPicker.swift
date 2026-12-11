import AppKit
import LuluBotClient
import PhotosUI
import UniformTypeIdentifiers

/// 「+」菜单「照片」：系统照片选择器以表单挂在当前窗口（不需要相册权限），
/// 选中的照片与视频导出为临时文件后交给调用方作为附件插入输入框
@MainActor
final class PhotoAttachmentPicker: NSObject, PHPickerViewControllerDelegate {
    /// 正在展示的选择器（选择器只被弱引用持有，展示期间由这里保活）
    private static var active: PhotoAttachmentPicker?
    /// 选择器表单的默认尺寸（系统选择器不给出合适的尺寸，不指定只有一条工具栏高）
    private static let preferredSize = NSSize(width: 720, height: 540)
    /// 表单与窗口边缘保留的间距（窗口比默认尺寸小时按窗口收缩）
    private static let windowMargin: CGFloat = 24

    private nonisolated let onPicked: @MainActor @Sendable ([URL]) -> Void

    private init(onPicked: @escaping @MainActor @Sendable ([URL]) -> Void) {
        self.onPicked = onPicked
    }

    static func present(in window: NSWindow?, onPicked: @escaping @MainActor @Sendable ([URL]) -> Void) {
        guard let host = window?.contentViewController else { return }
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .videos])
        // 导出为通用格式（JPEG / H.264），避免 HEIC 等 Agent 读不了的格式
        config.preferredAssetRepresentationMode = .compatible
        let coordinator = PhotoAttachmentPicker(onPicked: onPicked)
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = coordinator
        let available = host.view.bounds.size
        let size = NSSize(
            width: min(preferredSize.width, available.width - 2 * windowMargin),
            height: min(preferredSize.height, available.height - 2 * windowMargin)
        )
        // 表单按视图本身的尺寸展示（preferredContentSize 对它无效）
        picker.view.setFrameSize(size)
        picker.preferredContentSize = size
        active = coordinator
        host.presentAsSheet(picker)
    }

    nonisolated func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        MainActor.assumeIsolated {
            picker.dismiss(nil)
            Self.active = nil
        }
        guard !results.isEmpty else { return }
        let collected = ExportedURLs()
        let group = DispatchGroup()
        for (index, result) in results.enumerated() {
            group.enter()
            Self.export(result.itemProvider) { url in
                if let url { collected.set(url, at: index) }
                group.leave()
            }
        }
        group.notify(queue: .main) { [onPicked] in
            let urls = collected.ordered
            if !urls.isEmpty { MainActor.assumeIsolated { onPicked(urls) } }
        }
    }

    /// 把一张照片或一段视频导出到临时目录；大图按相册发图策略缩放压缩（与 iOS 一致）
    private nonisolated static func export(_ provider: NSItemProvider, completion: @escaping @Sendable (URL?) -> Void) {
        let isVideo = provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        let type = isVideo ? UTType.movie : UTType.image
        _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
            guard let url else { return completion(nil) }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("lulubot-photo-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let baseName = url.deletingPathExtension().lastPathComponent
            if !isVideo, let optimized = ImageUploadOptimizer.optimize(fileAt: url, policy: .photoPickerPolicy) {
                let destination = directory.appendingPathComponent("\(baseName).\(optimized.fileExtension)")
                completion((try? optimized.data.write(to: destination)) != nil ? destination : nil)
            } else {
                let destination = directory.appendingPathComponent(url.lastPathComponent)
                completion((try? FileManager.default.copyItem(at: url, to: destination)) != nil ? destination : nil)
            }
        }
    }
}

/// 并发导出时按选择顺序收集结果
private final class ExportedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var byIndex: [Int: URL] = [:]

    func set(_ url: URL, at index: Int) {
        lock.withLock { byIndex[index] = url }
    }

    var ordered: [URL] {
        lock.withLock { byIndex.sorted { $0.key < $1.key }.map(\.value) }
    }
}
