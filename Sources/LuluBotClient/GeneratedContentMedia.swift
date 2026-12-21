import Foundation

/// 生成内容媒体文件缓存（Mac 与 iOS 共用）：远程内容 HTTP 地址按需下载到本地缓存，供图片封面、图片预览与未知类型兜底预览复用
@MainActor
public enum GeneratedContentMediaCache {
    /// 内容缓存根目录（按 URL 路径稳定复用，隧道回环端口变化不影响缓存命中）
    private static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/generated-content", isDirectory: true)
    }

    /// 把远程 HTTP 内容地址下载到本地缓存；本地文件 URL 直接返回；失败或取消失败返回 nil
    public static func localURL(for remoteURL: URL) async -> URL? {
        if remoteURL.isFileURL {
            return remoteURL
        }
        guard remoteURL.scheme == "http" || remoteURL.scheme == "https" else { return nil }
        let destination = cacheFileURL(for: remoteURL)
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

    /// 按 URL 路径推导缓存文件位置，保留扩展名供 ImageIO / Quick Look 识别格式
    private static func cacheFileURL(for remoteURL: URL) -> URL {
        let components = remoteURL.pathComponents
            .filter { $0 != "/" && !$0.isEmpty && $0 != "." && $0 != ".." }
            .map { sanitize($0) }
        var url = cacheRoot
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
}
