import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

/// 生成内容媒体文件缓存：远程内容 HTTP 地址按需下载到本地缓存，供图片封面、图片预览与未知类型兜底预览复用
@MainActor
enum GeneratedContentMediaCache {
    /// 内容缓存根目录（按 URL 路径稳定复用，隧道回环端口变化不影响缓存命中）
    private static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/generated-content", isDirectory: true)
    }

    /// 把远程 HTTP 内容地址下载到本地缓存；本地文件 URL 直接返回；失败或取消返回 nil
    static func localURL(for remoteURL: URL) async -> URL? {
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

/// 生成内容图片封面：按需下载可见卡片图片并后台降采样解码，加载中/失败显示占位而非坏图
struct GeneratedContentImageCover: View {
    /// 封面降采样最大长边像素
    private static let maxPixelSize = 600

    let remoteURL: URL

    @State private var image: CGImage?
    @State private var didFail = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFill()
            } else if didFail {
                Image(systemName: "photo")
                    .font(.title2)
                    .foregroundStyle(.tertiary)
            } else {
                ProgressView()
                    .controlSize(.small)
                    .tint(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
        .clipped()
        .task(id: remoteURL) {
            await load()
        }
    }

    private func load() async {
        didFail = false
        image = nil
        guard let localURL = await GeneratedContentMediaCache.localURL(for: remoteURL) else {
            didFail = true
            return
        }
        guard !Task.isCancelled else { return }
        let decoded = await PreviewImageCache.shared.loadImage(
            for: localURL,
            maxPixelSize: Self.maxPixelSize,
            priority: .utility
        )
        if Task.isCancelled { return }
        if let decoded {
            image = decoded
        } else {
            didFail = true
        }
    }
}
