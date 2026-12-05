import Foundation
import LuluBotCore

/// 对话里本地文件的元数据缓存（图片尺寸、可达性、文件副标题）：由后台预编译写入，视图热路径零磁盘 I/O
@MainActor
public final class MediaMetadataCache {
    public static let shared = MediaMetadataCache()

    /// 图片尺寸缓存的条目上限
    private static let imageSizeCapacity = 4096
    /// 文件可达性缓存的条目上限
    private static let reachabilityCapacity = 4096

    /// 本地文件可达性缓存（后台探测写入，视图层零 fileExists）
    private var reachabilityCache = BoundedCache<String, Bool>(capacity: reachabilityCapacity)
    /// 图片显示尺寸（只存宽高，条目很小）：图片加载前按精确尺寸占位
    private var imageSizes = BoundedCache<String, CGSize>(capacity: imageSizeCapacity)
    private var fileSubtitleCache: [String: String] = [:]

    private init() {}

    public func cachedImageSize(for url: URL) -> CGSize? {
        imageSizes[url.path]
    }

    public func storeImageSize(_ size: CGSize, forPath path: String) {
        imageSizes[path] = size
    }

    public func cachedReachablePaths(from paths: [String]) -> (reachable: Set<String>, uncached: [String]) {
        var reachable: Set<String> = []
        var uncached: [String] = []
        for path in paths {
            if let exists = reachabilityCache[path] {
                if exists { reachable.insert(path) }
            } else {
                uncached.append(path)
            }
        }
        return (reachable, uncached)
    }

    public func storeReachability(_ exists: Bool, forPath path: String) {
        reachabilityCache[path] = exists
    }

    public func cachedFileSubtitle(for url: URL) -> String? {
        fileSubtitleCache["\(L10n.resolved.rawValue):\(url.path)"]
    }

    public func storeFileSubtitle(_ subtitle: String, forPath path: String) {
        fileSubtitleCache["\(L10n.resolved.rawValue):\(path)"] = subtitle
    }
}
