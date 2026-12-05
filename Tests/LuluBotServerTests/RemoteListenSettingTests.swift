import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("远程访问开关：Mac 上打开即在本机回环与 Tailscale 地址监听，无需重启 server")
struct RemoteListenSettingTests {
    @Test("打开后可经 127.0.0.1 远程连接，关闭后停止监听")
    func settingTogglesListener() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")
        )
        // 用随机高位端口，避免与本机正在运行的 server（7788）冲突
        let port = Int.random(in: 40000...60000)
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test", remoteAccessPort: port)
        try server.start()
        #expect(server.webSocketPort == nil)

        var settings = server.engine.featureSettings
        settings.enableRemoteAccess = true
        server.engine.updateFeatureSettings(settings)
        #expect(server.webSocketPort == port)
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: port), kind: .mobile)
        client.start()
        defer { client.stop() }
        #expect(await client.waitUntilReady(timeout: .seconds(3)))

        settings.enableRemoteAccess = false
        server.engine.updateFeatureSettings(settings)
        #expect(server.webSocketPort == nil)
    }
}
