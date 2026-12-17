import Foundation
import Testing
@testable import LuluBotClient
import LuluBotKit

@MainActor
@Suite("远程文件缓存：重连同一台 server 不清空，冷启动直接用")
struct RemoteFilesCacheTests {
    @Test("重新连接同一台 server 后，已下载的文件仍可直接读到；换一台 server 读不到")
    func cacheSurvivesReconnectToSameServer() throws {
        let endpoint = EngineEndpoint.webSocket(host: "cache-test-\(UUID().uuidString.prefix(8))", port: 7788)
        let files = RemoteFiles.shared
        // RemoteFiles 只弱引用客户端，测试里自己持有
        let first = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        files.reset(client: first)
        let root = files.cacheRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/avatars/a-1.png"
        let local = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: local)

        let again = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        files.reset(client: again)
        #expect(files.cached(path) == local.path)

        let other = EngineClient(endpoint: .webSocket(host: "other-\(UUID().uuidString.prefix(8))", port: 7788), serverURL: nil, kind: .mobile)
        files.reset(client: other)
        #expect(files.cached(path) == nil)
        files.reset(client: nil)
    }

    @Test("已下载角标：远程且已缓存才算已下载；本机模式与未下载都不显示，换连接后重新判定")
    func downloadedBadgeState() throws {
        let files = RemoteFiles.shared
        let path = "/attachments/song-\(UUID().uuidString.prefix(8)).m4a"
        files.reset(client: nil)
        files.checkDownloaded(path)
        #expect(!files.isDownloaded(path))

        let client = EngineClient(endpoint: .webSocket(host: "badge-\(UUID().uuidString.prefix(8))", port: 7788), serverURL: nil, kind: .mobile)
        files.reset(client: client)
        let root = files.cacheRoot
        defer { try? FileManager.default.removeItem(at: root) }
        files.checkDownloaded(path)
        #expect(!files.isDownloaded(path))

        let local = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: local)
        files.checkDownloaded(path)
        #expect(files.isDownloaded(path))

        files.reset(client: nil)
        #expect(!files.isDownloaded(path))
    }
    @Test("移除下载：只删客户端缓存，移除后不再算已下载；本机模式不提供这一项")
    func removeDownloadDeletesCacheOnly() throws {
        let files = RemoteFiles.shared
        let path = "/attachments/doc-\(UUID().uuidString.prefix(8)).pdf"
        files.reset(client: nil)
        #expect(!files.canRemoveDownload(path))

        let client = EngineClient(endpoint: .webSocket(host: "remove-\(UUID().uuidString.prefix(8))", port: 7788), serverURL: nil, kind: .mobile)
        files.reset(client: client)
        let root = files.cacheRoot
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: local)
        files.checkDownloaded(path)
        #expect(files.canRemoveDownload(path))

        files.removeDownload(path)
        #expect(!files.isDownloaded(path))
        #expect(!FileManager.default.fileExists(atPath: local.path))
        #expect(files.cached(path) == nil)
        #expect(!files.canRemoveDownload(path))
        files.reset(client: nil)
    }
}

@MainActor
@Suite("远程文件缓存清理")
struct RemoteFilesCacheClearTests {
    @Test("clearCache(for:) 删除指定服务器的远程文件缓存目录")
    func clearCacheRemovesEndpointDirectory() throws {
        let endpoint = EngineEndpoint.webSocket(host: "clear-\(UUID().uuidString.prefix(8))", port: 7788)
        let client = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        let files = RemoteFiles()
        files.reset(client: client)
        let root = files.cacheRoot
        let local = root.appendingPathComponent("/avatars/a.png")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: local)
        #expect(FileManager.default.fileExists(atPath: root.path))

        RemoteFiles.clearCache(for: endpoint)
        #expect(!FileManager.default.fileExists(atPath: root.path))
        files.reset(client: nil)
    }
}
