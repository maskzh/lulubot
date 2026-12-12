import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

/// 收集 server 推来的事件
@MainActor
private final class EventBox {
    private(set) var events: [EngineEvent] = []

    func append(_ event: EngineEvent) {
        events.append(event)
    }

    /// 是否收到指定值的语音识别可用性事件
    func hasSpeechRecognitionEvent(_ value: Bool) -> Bool {
        events.contains(where: { event in
            if case .speechRecognitionAvailable(let available) = event { return available == value }
            return false
        })
    }
}

@MainActor
@Suite("密钥经 server 读写")
struct SecretServerTests {
    @Test("设置、查询、清除只返回状态，明文不回传")
    func roundTripsThroughEngineServer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(atPath: socketURL.path + ".lock")
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")
        )
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        // 隔离系统钥匙串与测试进程可能存在的 DEEPSEEK_API_KEY
        let secretStore = InMemorySecretStore()
        server.secrets = Secrets(store: secretStore, environment: [:])
        try server.start()

        let client = EngineClient(socketURL: socketURL, serverURL: nil)
        defer { client.stop() }
        client.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while !client.isReady, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(client.isReady)

        // 初始快照：未配置密钥，语音识别不可用
        guard case .snapshot(let initialSnapshot, _) = try await client.request(.snapshot) else {
            Issue.record("应答应为 snapshot")
            return
        }
        #expect(initialSnapshot.speechRecognitionAvailable == false)
        let events = EventBox()
        client.onEvent = { events.append($0) }

        guard case .secretStatus(let initial) = try await client.request(.secretStatus(name: SecretName.deepseekAPIKey)) else {
            Issue.record("应答应为 secretStatus")
            return
        }
        #expect(initial == .notConfigured)

        let saved = try await client.request(.setSecret(name: SecretName.deepseekAPIKey, value: "  sk-roundtrip  "))
        guard case .secretStatus(let afterSave) = saved else {
            Issue.record("应答应为 secretStatus")
            return
        }
        #expect(afterSave == SecretStatus(isConfigured: true, source: .keychain))
        #expect(try secretStore.storedValue(named: SecretName.deepseekAPIKey) == "sk-roundtrip")
        #expect(!String(decoding: try JSONEncoder().encode(saved), as: UTF8.self).contains("sk-roundtrip"))
        #expect(events.hasSpeechRecognitionEvent(true))
        guard case .snapshot(let afterSaveSnapshot, _) = try await client.request(.snapshot) else {
            Issue.record("应答应为 snapshot")
            return
        }
        #expect(afterSaveSnapshot.speechRecognitionAvailable == true)

        guard case .secretStatus(let cleared) = try await client.request(.setSecret(name: SecretName.deepseekAPIKey, value: nil)) else {
            Issue.record("应答应为 secretStatus")
            return
        }
        #expect(cleared == .notConfigured)
        #expect(try secretStore.storedValue(named: SecretName.deepseekAPIKey) == nil)
        #expect(events.hasSpeechRecognitionEvent(false))
        guard case .snapshot(let clearedSnapshot, _) = try await client.request(.snapshot) else {
            Issue.record("应答应为 snapshot")
            return
        }
        #expect(clearedSnapshot.speechRecognitionAvailable == false)

        do {
            _ = try await client.request(.setSecret(name: "OTHER_SECRET", value: "x"))
            Issue.record("白名单外的名字应失败")
        } catch {
            #expect(error.localizedDescription.contains("OTHER_SECRET"))
        }
    }
}
