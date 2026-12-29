import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 制品媒体文件缓存（Mac 与 iOS 共用）：远程内容 HTTP 地址按需下载到本地缓存，供图片封面、图片预览与未知类型兜底预览复用
@MainActor
public enum ArtifactMediaCache {
    /// 内容缓存根目录（按稳定 serverId 分区，再按 URL 路径复用；隧道回环端口变化不影响缓存命中）
    private static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/artifacts", isDirectory: true)
    }

    /// 把远程 HTTP 内容地址下载到本地缓存；本地文件 URL 直接返回；失败或取消失败返回 nil
    public static func localURL(for remoteURL: URL, serverId: String) async -> URL? {
        if remoteURL.isFileURL {
            return remoteURL
        }
        guard remoteURL.scheme == "http" || remoteURL.scheme == "https" else { return nil }
        let destination = cacheFileURL(for: remoteURL, serverId: serverId)
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        do {
            let (data, response) = try await URLSession.shared.data(from: remoteURL)
            try Task.checkCancellation()
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                return nil
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            return nil
        }
    }

    /// 同步返回与远程下载完全一致的本地缓存路径（不触发网络与目录创建）
    public static func cachedLocalURL(for remoteURL: URL, serverId: String) -> URL {
        cacheFileURL(for: remoteURL, serverId: serverId)
    }

    /// 把本地生成的数据原子写入磁盘缓存，返回与远程下载共用的缓存文件位置
    @discardableResult
    public static func saveLocalData(_ data: Data, for remoteURL: URL, serverId: String) throws -> URL {
        let destination = cacheFileURL(for: remoteURL, serverId: serverId)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        return destination
    }

    /// 按稳定 serverId 分区后再按 URL 路径推导缓存文件位置，保留扩展名供 ImageIO / Quick Look 识别格式
    static func cacheFileURL(for remoteURL: URL, serverId: String) -> URL {
        let components = remoteURL.pathComponents
            .filter { $0 != "/" && !$0.isEmpty && $0 != "." && $0 != ".." }
            .map { sanitize($0) }
        var url = cacheRoot.appendingPathComponent(sanitize(serverId), isDirectory: true)
        for component in components {
            url.appendPathComponent(component, isDirectory: false)
        }
        if url.pathExtension.isEmpty {
            url.appendPathExtension("bin")
        }
        return url
    }

    /// 清理路径段中的非法字符，避免越出缓存目录
    private static func sanitize(_ component: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        let cleaned = component.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return cleaned.isEmpty ? "_" : String(cleaned)
    }
    /// 对话流内联制品图片的缩略图最大长边像素（600px，不直接解原始大图）
    public static let inlineThumbnailMaxPixelSize: CGFloat = 600

    /// 内联缩略图的内存缓存条数上限
    private static let inlineThumbnailCacheCountLimit = 128

    /// 内存缓存已解码缩略图数据（键为远程地址）
    private static let inlineThumbnailCache: NSCache<NSString, ArtifactInlineImageBox> = {
        let cache = NSCache<NSString, ArtifactInlineImageBox>()
        cache.countLimit = inlineThumbnailCacheCountLimit
        return cache
    }()

    /// 内联缩略图结果（编码后的 JPEG 数据与像素尺寸，可跨线程安全传递）
    public struct ArtifactInlineImage: Sendable {
        public let data: Data
        public let pixelSize: CGSize

        public init(data: Data, pixelSize: CGSize) {
            self.data = data
            self.pixelSize = pixelSize
        }
    }

    /// NSCache 只保存类实例的包装盒
    private final class ArtifactInlineImageBox: @unchecked Sendable {
        let image: ArtifactInlineImage

        init(_ image: ArtifactInlineImage) {
            self.image = image
        }
    }

    /// 内联缩略图内存缓存键（按 serverId + 远程地址 + 像素规格区分，读写共用同一键）
    private static func inlineThumbnailCacheKey(for remoteURL: URL, serverId: String, maxPixelSize: CGFloat) -> NSString {
        "\(serverId)|\(remoteURL.absoluteString)#\(Int(maxPixelSize))" as NSString
    }

    /// 读取已缓存的 600px 内联缩略图（未命中返回 nil，不触发网络与解码）
    public static func cachedInlineImage(
        for remoteURL: URL,
        serverId: String,
        maxPixelSize: CGFloat = inlineThumbnailMaxPixelSize
    ) -> ArtifactInlineImage? {
        inlineThumbnailCache.object(
            forKey: inlineThumbnailCacheKey(for: remoteURL, serverId: serverId, maxPixelSize: maxPixelSize)
        )?.image
    }

    /// 下载并按 600px 长边降采样解码为内联缩略图（内存缓存优先，磁盘缓存复用 localURL）
    public static func loadInlineImage(
        for remoteURL: URL,
        serverId: String,
        maxPixelSize: CGFloat = inlineThumbnailMaxPixelSize
    ) async -> ArtifactInlineImage? {
        let key = inlineThumbnailCacheKey(for: remoteURL, serverId: serverId, maxPixelSize: maxPixelSize)
        if let hit = inlineThumbnailCache.object(forKey: key) { return hit.image }
        guard let localURL = await localURL(for: remoteURL, serverId: serverId) else { return nil }
        guard !Task.isCancelled else { return nil }
        let decoded = await Task.detached(priority: .userInitiated) {
            Self.decodeThumbnail(at: localURL, maxPixelSize: maxPixelSize)
        }.value
        guard let decoded else { return nil }
        inlineThumbnailCache.setObject(ArtifactInlineImageBox(decoded), forKey: key)
        return decoded
    }

    /// 后台按最大长边降采样解码并编码为 JPEG，供内联图片展示
    nonisolated private static func decodeThumbnail(at url: URL, maxPixelSize: CGFloat) -> ArtifactInlineImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return ArtifactInlineImage(
            data: output as Data,
            pixelSize: CGSize(width: cgImage.width, height: cgImage.height)
        )
    }

}
