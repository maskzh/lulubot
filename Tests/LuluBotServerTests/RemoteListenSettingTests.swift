import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("远程访问设置：Mac 上改设置即开关 WebSocket 监听，无需重启 server")
struct RemoteListenSettingTests {
    @Test("设置监听地址后可远程连接，清空后关闭监听")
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
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        try server.start()
        #expect(server.webSocketPort == nil)

        var settings = server.engine.featureSettings
        // 地址解析不接受 0 端口，取一个随机高位端口
        settings.remoteListenAddress = "127.0.0.1:\(Int.random(in: 40000...60000))"
        server.engine.updateFeatureSettings(settings)
        let port = try #require(server.webSocketPort)
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: port), kind: .mobile)
        client.start()
        defer { client.stop() }
        #expect(await client.waitUntilReady(timeout: .seconds(3)))

        settings.remoteListenAddress = ""
        server.engine.updateFeatureSettings(settings)
        #expect(server.webSocketPort == nil)
    }
}
