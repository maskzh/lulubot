import Foundation
import Testing
import LuluBotCore
import LuluBotKit
@testable import LuluBotClient

@MainActor
@Suite("制品媒体缓存：按 serverId 隔离、端口无关与缩略图命中")
struct ArtifactMediaCacheTests {
    @Test("磁盘缓存按稳定 serverId 分区，隧道端口变化不改变命中的缓存路径")
    func diskCachePathIsPartitionedByServerAndPortIndependent() throws {
        let urlA = try #require(URL(string: "http://127.0.0.1:1111/artifacts/img-1/v1/content.png"))
        let urlB = try #require(URL(string: "http://127.0.0.1:2222/artifacts/img-1/v1/content.png"))
        let localA = ArtifactMediaCache.cacheFileURL(for: urlA, serverId: "local")
        let localB = ArtifactMediaCache.cacheFileURL(for: urlB, serverId: "local")
        let remote = ArtifactMediaCache.cacheFileURL(for: urlA, serverId: "remote:7788")

        #expect(localA == localB)
        #expect(localA != remote)
        #expect(localA.path.contains("/artifacts/local/"))
        #expect(remote.path.contains("/artifacts/remote_7788/"))
        #expect(localA.lastPathComponent == "content.png")
    }

    @Test("网页封面本地写入与远程下载共用同一缓存路径，端口变化仍命中同一本地文件")
    func coverLocalAndRemoteShareCachePath() async throws {
        let meta = ArtifactMeta(
            id: "web-cover-1",
            kind: ArtifactKind.web,
            title: "网页封面",
            currentVersion: 1,
            versions: [ArtifactVersion(version: 1, fileCount: 1, totalBytes: 10)]
        )
        let ref = meta.coverReference()
        #expect(ref.httpPath == "/artifacts/web-cover-1/.covers/v1.jpg")
        let localURL = try #require(EngineSession.resolveArtifactURL(endpoint: .unix(path: "/tmp/s.sock"), reference: ref, tunnel: nil))
        let remoteURL = try #require(EngineSession.resolveArtifactURL(endpoint: .webSocket(host: "10.0.0.2", port: 8899), reference: ref, tunnel: nil))
        #expect(localURL.path == "/artifacts/web-cover-1/.covers/v1.jpg")
        #expect(remoteURL.path == "/artifacts/web-cover-1/.covers/v1.jpg")

        let localCache = ArtifactMediaCache.cachedLocalURL(for: localURL, serverId: "cover-test")
        let remoteCache = ArtifactMediaCache.cachedLocalURL(for: remoteURL, serverId: "cover-test")
        #expect(localCache == remoteCache)
        defer { try? FileManager.default.removeItem(at: localCache) }

        let saved = try ArtifactMediaCache.saveLocalData(Data([0xFF, 0xD8, 0xFF, 0xE0]), for: localURL, serverId: "cover-test")
        #expect(saved == localCache)
        #expect(FileManager.default.fileExists(atPath: localCache.path))
        // 本地生成落盘后，远程下载入口直接命中同一文件，不触发网络
        let hit = await ArtifactMediaCache.localURL(for: remoteURL, serverId: "cover-test")
        #expect(hit == localCache)
    }

    @Test("内联缩略图写入后可按默认尺寸键命中，且不同 serverId 的同 URL 不串缓存")
    func inlineThumbnailCacheHitAndCrossServerIsolation() async throws {
        // 1x1 PNG：仅用于验证 ImageIO 解码与内存缓存键一致
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let data = try #require(Data(base64Encoded: pngBase64))
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-artifact-thumb-\(UUID().uuidString).png")
        try data.write(to: tempURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let first = await ArtifactMediaCache.loadInlineImage(for: tempURL, serverId: "server-a")
        #expect(first != nil)
        #expect(ArtifactMediaCache.cachedInlineImage(for: tempURL, serverId: "server-a") != nil)

        // 删除源文件后再次加载仍应命中内存缓存，验证 cachedInlineImage 与写入键一致
        try FileManager.default.removeItem(at: tempURL)
        let hit = await ArtifactMediaCache.loadInlineImage(for: tempURL, serverId: "server-a")
        #expect(hit != nil)
        #expect(hit?.data == first?.data)

        // 相同 URL 在另一台服务器下不能命中/串用
        #expect(ArtifactMediaCache.cachedInlineImage(for: tempURL, serverId: "server-b") == nil)
        let otherServer = await ArtifactMediaCache.loadInlineImage(for: tempURL, serverId: "server-b")
        #expect(otherServer == nil)
    }
}
