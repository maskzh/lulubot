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

    @Test("预览路由：Markdown 本地文件走应用内渲染，其余本地文件走系统 QuickLook，网页链接交给系统打开")
    func previewRouteClassification() {
        for ext in ["md", "MD", "markdown", "mdown", "mkd"] {
            #expect(MediaPreviewRouter.route(for: URL(fileURLWithPath: "/tmp/sample.\(ext)")) == .markdownPreview)
        }
        for ext in ["png", "jpg", "heic", "gif", "svg", "pdf", "mp4", "mp3", "txt", "zip"] {
            #expect(MediaPreviewRouter.route(for: URL(fileURLWithPath: "/tmp/sample.\(ext)")) == .systemQuickLook)
        }
        #expect(MediaPreviewRouter.route(for: URL(string: "https://example.com/readme.md")!) == .externalURL)
        #expect(MediaPreviewRouter.route(for: URL(string: "https://example.com/photo.png")!) == .externalURL)
    }

    @Test("Markdown 预览文本加载：正常 UTF-8 读取并剥离 BOM，超限或非 UTF-8 返回 nil 以便回退 QuickLook")
    func markdownPreviewTextLoading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("LuluBotMarkdownPreviewTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let validURL = dir.appendingPathComponent("notes.md")
        try "\u{FEFF}# 标题\n\n正文内容".write(to: validURL, atomically: true, encoding: .utf8)
        #expect(MediaPreviewRouter.loadMarkdownPreviewText(at: validURL) == "# 标题\n\n正文内容")

        let largeURL = dir.appendingPathComponent("large.md")
        try String(repeating: "a", count: 256).write(to: largeURL, atomically: true, encoding: .utf8)
        #expect(MediaPreviewRouter.loadMarkdownPreviewText(at: largeURL, maxBytes: 128) == nil)

        let binaryURL = dir.appendingPathComponent("broken.md")
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: binaryURL)
        #expect(MediaPreviewRouter.loadMarkdownPreviewText(at: binaryURL) == nil)

        #expect(MediaPreviewRouter.loadMarkdownPreviewText(at: dir.appendingPathComponent("missing.md")) == nil)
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
}
