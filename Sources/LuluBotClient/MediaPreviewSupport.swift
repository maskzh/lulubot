import Foundation
#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// 附件与内联标签的预览方式路由
public enum MediaPreviewRoute: Equatable, Sendable {
    /// Markdown 本地文件：应用内用原生 MarkdownView 渲染预览
    case markdownPreview
    /// 图片本地文件：iOS 走应用内多图预览（支持翻页与下滑关闭），Mac 保持系统 Quick Look
    case imagePreview
    /// 纯文本 / JSON / 源码等文本文件：交由系统分享面板（可存储到文件或用其他应用打开）
    case systemShare
    /// 其余本地文件（含图片）：Mac 与 iOS 都走系统 Quick Look
    case systemQuickLook
    /// 非本地文件 URL（网页或外部链接）：交由系统默认方式打开
    case externalURL
}

/// 跨平台预览路由决策（Mac 与 iOS 共用，避免双端判断分叉）
public enum MediaPreviewRouter {
    /// 识别为 Markdown 文档的文件扩展名（全小写）
    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    /// 应用内 Markdown 预览允许读取的最大字节数（1 MiB，超大文件回退系统 Quick Look 避免卡顿）
    public static let maxMarkdownPreviewBytes = 1024 * 1024
    /// 走应用内图片预览的扩展名（全小写；排除 SVG 等矢量图，继续交给系统 Quick Look 渲染）
    public static let imagePreviewExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "bmp", "tif", "tiff",
    ]
    /// 文本类文件走系统 Quick Look 预览的大小上限（超过 1 MiB 改走系统分享 / 用其他应用打开，避免大文件空白卡顿）
    public static let maxTextQuickLookBytes: Int64 = 1024 * 1024
    /// 文本类文件扩展名（全小写）：小文件走系统 Quick Look，大文件走系统分享
    public static let textFileExtensions: Set<String> = [
        "json", "jsonc", "json5", "txt", "text", "log", "csv", "tsv", "xml", "plist",
        "yaml", "yml", "toml", "ini", "conf", "cfg", "env", "properties", "lock",
        "sh", "zsh", "bash", "fish", "py", "rb", "php", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "swift", "go", "rs", "java", "kt", "kts", "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "cs",
        "sql", "css", "scss", "less", "gradle", "dockerfile", "gitignore", "editorconfig",
    ]

    /// 按 URL 类型与文件大小决定预览链路：文本类文件不超过 1 MiB 走系统 Quick Look，超过则走系统分享
    /// - Parameter fileSize: 文件字节数；nil 时若本地文件存在则读取实际大小，远程文件未下载时无法判断则按 Quick Look 处理
    public static func route(for url: URL, fileSize: Int64? = nil) -> MediaPreviewRoute {
        guard url.isFileURL else { return .externalURL }
        let ext = url.pathExtension.lowercased()
        if markdownExtensions.contains(ext) {
            return .markdownPreview
        }
        if imagePreviewExtensions.contains(ext) {
            return .imagePreview
        }
        if textFileExtensions.contains(ext) {
            let resolvedSize = fileSize ?? localFileSize(at: url)
            if let resolvedSize, resolvedSize > maxTextQuickLookBytes {
                return .systemShare
            }
            return .systemQuickLook
        }
        return .systemQuickLook
    }

    /// 读取本地常规文件字节数；不存在或读取失败返回 nil
    private static func localFileSize(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize else {
            return nil
        }
        return Int64(size)
    }

    /// 读取本地 Markdown 文件正文供应用内渲染；不存在、超限或非 UTF-8 时返回 nil 以便调用方回退 Quick Look
    public nonisolated static func loadMarkdownPreviewText(
        at url: URL,
        maxBytes: Int = maxMarkdownPreviewBytes
    ) -> String? {
        guard url.isFileURL, maxBytes > 0 else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize <= maxBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count <= maxBytes,
              var text = String(data: data, encoding: .utf8) else {
            return nil
        }
        // 剥离 UTF-8 BOM，避免首行标题（# ）被 BOM 破坏无法按标题解析
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        return text
    }
}

#if canImport(ImageIO) && canImport(CoreGraphics)
/// 进程内图片解码与有界内存缓存（iOS 缩略图使用）：
/// - 全部磁盘读取、像素解压缩与按屏降采样均在后台线程通过 ImageIO 完成，主线程零阻塞
/// - 并发请求同一文件与尺寸时自动合流去重，避免重复解码
/// - 按解码后 RGBA 像素字节计费，受总内存上限约束并响应系统内存压力回收
@MainActor
public final class PreviewImageCache {
    public static let shared = PreviewImageCache()

    /// 全屏预览默认最大长边像素（兼顾 Retina 清晰度与内存占用）
    public nonisolated static let defaultPreviewMaxPixelSize = 2560
    /// 对话流内联缩略图默认最大长边像素
    public nonisolated static let defaultThumbnailMaxPixelSize = 960
    /// 缓存默认像素字节上限（64 MB）
    public nonisolated static let defaultCacheByteLimit = 64 * 1024 * 1024
    /// 每个 RGBA 像素的字节数
    private nonisolated static let bytesPerPixel = 4

    private final class Box: @unchecked Sendable {
        let image: CGImage
        let maxPixelSize: Int
        init(image: CGImage, maxPixelSize: Int) {
            self.image = image
            self.maxPixelSize = maxPixelSize
        }
    }

    private let cache = NSCache<NSString, Box>()
    /// 正在后台解码中的任务表（按缓存键去重）
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    /// 已知某路径对应的各档缓存键，便于按路径精准失效
    private var keysByPath: [String: Set<String>] = [:]

    public init(byteLimit: Int = defaultCacheByteLimit) {
        cache.totalCostLimit = byteLimit
    }

    /// 同步读取已命中缓存的位图（纯内存查找，零磁盘 I/O）
    public func cachedImage(for url: URL, maxPixelSize: Int = defaultPreviewMaxPixelSize) -> CGImage? {
        guard url.isFileURL else { return nil }
        let key = Self.cacheKey(path: url.path, maxPixelSize: maxPixelSize)
        return cache.object(forKey: key as NSString)?.image
    }

    /// 优先返回目标分辨率缓存；若尚未就绪则返回同路径任意已解码档位（如缩略图）供首帧即时占位
    public func bestCachedImage(for url: URL, preferredMaxPixelSize: Int = defaultPreviewMaxPixelSize) -> (image: CGImage, isFullTarget: Bool)? {
        guard url.isFileURL else { return nil }
        if let exact = cachedImage(for: url, maxPixelSize: preferredMaxPixelSize) {
            return (exact, true)
        }
        guard let candidates = keysByPath[url.path] else { return nil }
        var best: Box?
        for key in candidates {
            guard let box = cache.object(forKey: key as NSString) else { continue }
            if let currentBest = best {
                if box.maxPixelSize > currentBest.maxPixelSize {
                    best = box
                }
            } else {
                best = box
            }
        }
        guard let best else { return nil }
        return (best.image, best.maxPixelSize >= preferredMaxPixelSize)
    }

    /// 异步解码并写入缓存（同路径同档位并发调用自动合流）
    public func loadImage(
        for url: URL,
        maxPixelSize: Int = defaultPreviewMaxPixelSize,
        priority: TaskPriority = .userInitiated
    ) async -> CGImage? {
        guard url.isFileURL else { return nil }
        let normalizedMax = max(1, maxPixelSize)
        let key = Self.cacheKey(path: url.path, maxPixelSize: normalizedMax)
        if let hit = cache.object(forKey: key as NSString)?.image {
            return hit
        }
        if let running = inFlight[key] {
            return await running.value
        }

        let targetURL = url
        let path = url.path
        let task = Task<CGImage?, Never> { @MainActor [weak self] in
            let decoded: CGImage? = await Task.detached(priority: priority) {
                Self.decodeCGImage(at: targetURL, maxPixelSize: normalizedMax)
            }.value
            guard let self else { return decoded }
            self.inFlight.removeValue(forKey: key)
            if let decoded {
                let cost = Self.estimatedByteCost(of: decoded)
                self.cache.setObject(Box(image: decoded, maxPixelSize: normalizedMax), forKey: key as NSString, cost: cost)
                self.keysByPath[path, default: []].insert(key)
            }
            return decoded
        }
        inFlight[key] = task
        return await task.value
    }

    /// 失效指定路径的全部缓存档位
    public func invalidate(url: URL) {
        guard let keys = keysByPath.removeValue(forKey: url.path) else { return }
        for key in keys {
            cache.removeObject(forKey: key as NSString)
            inFlight.removeValue(forKey: key)?.cancel()
        }
    }

    /// 清空全部缓存并取消在途解码任务
    public func removeAll() {
        cache.removeAllObjects()
        keysByPath.removeAll()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
    }

    /// 使用 ImageIO 在后台线程降采样并立即解压缩为可零耗时绘制的 CGImage（不放大小图，自动纠正 EXIF 朝向）
    public nonisolated static func decodeCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard url.isFileURL,
              FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSize)
        ]
        if let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return thumb
        }
        let fallbackOptions: [CFString: Any] = [
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateImageAtIndex(source, 0, fallbackOptions as CFDictionary)
    }

    /// 估算解码后位图的内存字节成本
    public nonisolated static func estimatedByteCost(of image: CGImage) -> Int {
        max(1, image.width * image.height * bytesPerPixel)
    }

    private static func cacheKey(path: String, maxPixelSize: Int) -> String {
        "\(path)#\(maxPixelSize)"
    }
}
#endif
