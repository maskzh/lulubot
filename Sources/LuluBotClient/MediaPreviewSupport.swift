import Foundation
#if canImport(ImageIO) && canImport(CoreGraphics)
import CoreGraphics
import ImageIO
#endif

/// 附件与内联标签的预览方式路由
public enum MediaPreviewRoute: Equatable, Sendable {
    /// 静态光栅图片：iOS 走进程内原生图片查看器（绕开系统 QuickLook 进程外 XPC 冷启动与退场闪屏），Mac 仍走系统 Quick Look
    case inProcessImage
    /// 非光栅图片文件（PDF / 视频 / 音频 / 文档 / 代码 / SVG / 动图 GIF 等）：走系统 QuickLook
    case systemQuickLook
    /// 非本地文件 URL（网页或外部链接）：交由系统默认方式打开
    case externalURL
}

/// 跨平台预览路由决策（Mac 与 iOS 共用，避免双端判断分叉）
public enum MediaPreviewRouter {
    /// 可由进程内 ImageIO 异步解码并直接渲染的静态光栅图片扩展名（排除动图 GIF 与矢量 SVG）
    public static let inProcessImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "tif", "bmp", "ico"
    ]

    /// 按 URL 类型与文件扩展名决定预览链路
    public static func route(for url: URL) -> MediaPreviewRoute {
        guard url.isFileURL else { return .externalURL }
        let ext = url.pathExtension.lowercased()
        if inProcessImageExtensions.contains(ext) {
            return .inProcessImage
        }
        return .systemQuickLook
    }

    /// 是否适合在加入输入框草稿或收到路径时提前后台预解码
    public static func shouldPrewarm(url: URL) -> Bool {
        route(for: url) == .inProcessImage
    }
}

/// iOS 进程内图片预览的缩放倍率
public enum ImagePreviewGeometry {
    /// 缩放倍率下限
    public static let minZoomScale: CGFloat = 1.0
    /// 缩放倍率上限
    public static let maxZoomScale: CGFloat = 4.0
    /// 双击放大的目标倍率
    public static let doubleTapZoomScale: CGFloat = 2.0
}

#if canImport(ImageIO) && canImport(CoreGraphics)
/// 进程内图片解码与有界内存缓存（iOS 图片预览与缩略图使用）：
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

    /// 后台低优先级预解码本地图片（例如图片标签加入输入框草稿时触发，首次点击即可零延迟出图）
    public func prewarm(url: URL, maxPixelSize: Int = defaultPreviewMaxPixelSize) {
        guard MediaPreviewRouter.shouldPrewarm(url: url) else { return }
        let normalizedMax = max(1, maxPixelSize)
        let key = Self.cacheKey(path: url.path, maxPixelSize: normalizedMax)
        guard cache.object(forKey: key as NSString) == nil, inFlight[key] == nil else { return }
        Task { [weak self] in
            _ = await self?.loadImage(for: url, maxPixelSize: normalizedMax, priority: .utility)
        }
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
