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

/// 读取会阻塞的假密钥存储：模拟钥匙串授权框打开期间 SecItem 一直不返回
private final class BlockingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var value: String?
    private var released = false
    private var reads = 0

    /// 已发生的读取次数（命中缓存时不应增加）
    var readCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return reads
    }

    /// 是否已放行
    var isReleased: Bool {
        lock.lock()
        defer { lock.unlock() }
        return released
    }

    /// 放行全部读取，之后读取都返回 value
    func release(value: String?) {
        lock.lock()
        if released {
            lock.unlock()
            return
        }
        self.value = value
        released = true
        lock.unlock()
        gate.signal()
    }

    func storedValue(named name: String) throws -> String? {
        lock.lock()
        reads += 1
        let isReleased = released
        lock.unlock()
        // 未放行时一直等待，与钥匙串授权框未点击时一致
        if !isReleased { gate.wait() }
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func storeValue(_ value: String?, named name: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.value = value?.isEmpty == false ? value : nil
    }
}

@MainActor
@Suite("密钥经 server 读写")
struct SecretServerTests {
    @Test("钥匙串读取阻塞时仍能握手与应答，放行后更新可用性并广播、后续命中缓存")
    func blockedKeychainDoesNotStallServer() async throws {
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
        let blocking = BlockingSecretStore()
        let server = EngineServer(
            engine: BotEngine(store: store, dispatcher: dispatcher),
            socketURL: socketURL,
            build: "test",
            secretStore: blocking
        )
        // 兜底放行，避免实现阻塞主线程时用例自身卡死
        let watchdog = DispatchQueue.global()
        watchdog.asyncAfter(deadline: .now() + 5) { blocking.release(value: "sk-late") }
        try server.start()

        let client = EngineClient(socketURL: socketURL, serverURL: nil)
        defer { client.stop() }
        client.start()
        let readyDeadline = ContinuousClock.now + .seconds(5)
        while !client.isReady, ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(client.isReady)
        let events = EventBox()
        client.onEvent = { events.append($0) }

        // 钥匙串仍阻塞：握手与快照应已完成，可用性先按未配置处理
        #expect(!blocking.isReleased)
        guard case .snapshot(let blockedSnapshot, _) = try await client.request(.snapshot) else {
            Issue.record("应答应为 snapshot")
            return
        }
        #expect(!blocking.isReleased)
        #expect(blockedSnapshot.speechRecognitionAvailable == false)

        blocking.release(value: "sk-late")
        // 后台读完钥匙串后更新可用性并广播
        let updateDeadline = ContinuousClock.now + .seconds(5)
        while !events.hasSpeechRecognitionEvent(true), ContinuousClock.now < updateDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(events.hasSpeechRecognitionEvent(true))
        guard case .snapshot(let updatedSnapshot, _) = try await client.request(.snapshot) else {
            Issue.record("应答应为 snapshot")
            return
        }
        #expect(updatedSnapshot.speechRecognitionAvailable == true)

        // 已经缓存：连续查询不再读钥匙串
        let readsBefore = blocking.readCount
        _ = try await client.request(.secretStatus(name: SecretName.deepseekAPIKey))
        _ = try await client.request(.secretStatus(name: SecretName.deepseekAPIKey))
        #expect(blocking.readCount == readsBefore)
    }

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
