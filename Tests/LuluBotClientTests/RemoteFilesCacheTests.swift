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
}
