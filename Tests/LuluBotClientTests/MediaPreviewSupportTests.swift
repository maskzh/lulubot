import CoreGraphics
import Foundation
import ImageIO
import LuluBotClient
import LuluBotCore
import Testing
import UniformTypeIdentifiers

@Suite("媒体预览路由与图片解码缓存")
struct MediaPreviewSupportTests {
    /// 生成测试用纯色 PNG 文件，返回文件 URL
    private static func makeTempPNG(width: Int, height: Int, name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LuluBotPreviewTests", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).png")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "MediaPreviewSupportTests", code: 1)
        }
        ctx.setFillColor(red: 0.69, green: 0.42, blue: 0.19, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "MediaPreviewSupportTests", code: 2)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "MediaPreviewSupportTests", code: 3)
        }
        return url
    }

    @Test("预览路由精准区分静态光栅图、系统 QuickLook 与外部链接")
    func previewRouteClassification() {
        for ext in ["png", "PNG", "jpg", "JPEG", "webp", "heic", "heif", "tiff", "bmp", "ico"] {
            let url = URL(fileURLWithPath: "/tmp/sample.\(ext)")
            #expect(MediaPreviewRouter.route(for: url) == .inProcessImage)
            #expect(MediaPreviewRouter.shouldPrewarm(url: url))
        }

        for ext in ["gif", "svg", "pdf", "mp4", "mov", "md", "swift", "txt", "zip"] {
            let url = URL(fileURLWithPath: "/tmp/sample.\(ext)")
            #expect(MediaPreviewRouter.route(for: url) == .systemQuickLook)
            #expect(!MediaPreviewRouter.shouldPrewarm(url: url))
        }

        let remoteURL = URL(string: "https://example.com/photo.png")!
        #expect(MediaPreviewRouter.route(for: remoteURL) == .externalURL)
        #expect(!MediaPreviewRouter.shouldPrewarm(url: remoteURL))
    }

    @Test("ImageIO 解码大图按最大长边等比降采样且小图不放大")
    func decodeDownsamplesLargeAndPreservesSmall() throws {
        let largeURL = try Self.makeTempPNG(width: 1600, height: 1200, name: "large-\(UUID().uuidString)")
        let smallURL = try Self.makeTempPNG(width: 120, height: 80, name: "small-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: largeURL)
            try? FileManager.default.removeItem(at: smallURL)
        }

        let downsampled = try #require(PreviewImageCache.decodeCGImage(at: largeURL, maxPixelSize: 400))
        #expect(downsampled.width == 400)
        #expect(downsampled.height == 300)

        let preserved = try #require(PreviewImageCache.decodeCGImage(at: smallURL, maxPixelSize: 2560))
        #expect(preserved.width == 120)
        #expect(preserved.height == 80)

        let missing = PreviewImageCache.decodeCGImage(at: URL(fileURLWithPath: "/tmp/non-existent-\(UUID().uuidString).png"), maxPixelSize: 400)
        #expect(missing == nil)
    }

    @Test("内存缓存命中、缩略图首帧占位、并发去重与精准失效")
    @MainActor
    func cacheHitFallbackConcurrencyAndInvalidation() async throws {
        let urlA = try Self.makeTempPNG(width: 1200, height: 900, name: "cache-a-\(UUID().uuidString)")
        let urlB = try Self.makeTempPNG(width: 600, height: 400, name: "cache-b-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: urlA)
            try? FileManager.default.removeItem(at: urlB)
        }

        let cache = PreviewImageCache()
        #expect(cache.cachedImage(for: urlA, maxPixelSize: 400) == nil)
        #expect(cache.bestCachedImage(for: urlA, preferredMaxPixelSize: 1200) == nil)

        // 先加载缩略图，验证全屏请求可同步拿到缩略图作首帧占位
        let thumb = try #require(await cache.loadImage(for: urlA, maxPixelSize: 400))
        #expect(thumb.width == 400)
        let fallback = try #require(cache.bestCachedImage(for: urlA, preferredMaxPixelSize: 1200))
        #expect(fallback.image.width == 400)
        #expect(!fallback.isFullTarget)

        // 并发请求同一张大图，验证合流返回且写入全清缓存
        async let first = cache.loadImage(for: urlA, maxPixelSize: 1200)
        async let second = cache.loadImage(for: urlA, maxPixelSize: 1200)
        let (img1, img2) = await (first, second)
        #expect(img1?.width == 1200)
        #expect(img2?.width == 1200)

        let bestFull = try #require(cache.bestCachedImage(for: urlA, preferredMaxPixelSize: 1200))
        #expect(bestFull.image.width == 1200)
        #expect(bestFull.isFullTarget)

        // 加载另一张图后仅失效 urlA，确认隔离清理
        _ = await cache.loadImage(for: urlB, maxPixelSize: 600)
        cache.invalidate(url: urlA)
        #expect(cache.cachedImage(for: urlA, maxPixelSize: 400) == nil)
        #expect(cache.cachedImage(for: urlA, maxPixelSize: 1200) == nil)
        #expect(cache.cachedImage(for: urlB, maxPixelSize: 600) != nil)

        cache.removeAll()
        #expect(cache.cachedImage(for: urlB, maxPixelSize: 600) == nil)
    }

    @Test("输入框插入图片标签后自动在后台完成预解码缓存")
    @MainActor
    func insertingImageTokenPrewarmsSharedCache() async throws {
        let url = try Self.makeTempPNG(width: 640, height: 480, name: "prewarm-\(UUID().uuidString)")
        defer {
            PreviewImageCache.shared.invalidate(url: url)
            try? FileManager.default.removeItem(at: url)
        }
        PreviewImageCache.shared.invalidate(url: url)
        #expect(PreviewImageCache.shared.cachedImage(for: url) == nil)

        let drafts = ComposerDrafts()
        let attachment = ContextAttachment(kind: .image, displayName: url.lastPathComponent, pathOrURL: url.path)
        drafts.addAttachment(attachment, for: "bot-prewarm-test")

        // 轮询短窗口等待后台 utility 预热任务落入内存缓存
        var hit: CGImage?
        for _ in 0..<40 {
            if let cached = PreviewImageCache.shared.cachedImage(for: url) {
                hit = cached
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let decoded = try #require(hit)
        #expect(decoded.width == 640)
        #expect(decoded.height == 480)
    }

    @Test("预览面板几何居中计算与缩放倍率钳制")
    func panelGeometryAndZoomClamping() {
        #expect(ImagePreviewGeometry.clampedZoom(0.3) == ImagePreviewGeometry.minZoomScale)
        #expect(ImagePreviewGeometry.clampedZoom(2.5) == 2.5)
        #expect(ImagePreviewGeometry.clampedZoom(9.0) == ImagePreviewGeometry.maxZoomScale)

        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // 超大图应受屏幕占比限制并水平垂直居中
        let huge = ImagePreviewGeometry.macPanelFrame(imageSize: CGSize(width: 6000, height: 4000), visibleScreen: screen, scaleFactor: 2.0)
        #expect(huge.width <= (screen.width * ImagePreviewGeometry.maxScreenCoverageRatio).rounded(.down))
        #expect(huge.height <= (screen.height * ImagePreviewGeometry.maxScreenCoverageRatio).rounded(.down))
        #expect(abs(huge.midX - screen.midX) <= 1)
        #expect(abs(huge.midY - screen.midY) <= 1)

        // 极小图不小于面板最小尺寸
        let tiny = ImagePreviewGeometry.macPanelFrame(imageSize: CGSize(width: 60, height: 60), visibleScreen: screen, scaleFactor: 2.0)
        #expect(tiny.width >= ImagePreviewGeometry.minPanelWidth)
        #expect(tiny.height >= ImagePreviewGeometry.minPanelHeight)

        // 尺寸未知时采用默认面板尺寸并居中
        let unknown = ImagePreviewGeometry.macPanelFrame(imageSize: nil, visibleScreen: screen, scaleFactor: 2.0)
        #expect(unknown.width == ImagePreviewGeometry.defaultPanelWidth)
        #expect(unknown.height == ImagePreviewGeometry.defaultPanelHeight)
        #expect(abs(unknown.midX - screen.midX) <= 1)
    }
}
