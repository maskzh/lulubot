import Foundation
import Testing
import LuluBotCore
import LuluBotKit
@testable import LuluBotClient

@Suite("客户端本地偏好与缓存清理")
struct ClientPreferencesStoreTests {
    @Test("ClientPreferencesStore 用注入 suite 单 key JSON 存取本地偏好")
    func preferencesStoreRoundTrip() throws {
        let suite = "lulubot-prefs-\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let store = ClientPreferencesStore(suiteName: suite)
        #expect(store.load() == ClientPreferences())

        var prefs = ClientPreferences()
        prefs.language = .english
        prefs.chatFontSize = .large
        prefs.enableSelectionPopup = false
        prefs.notificationOpensIn = .standaloneWindow
        store.save(prefs)

        #expect(store.load() == prefs)
        let defaults = try #require(UserDefaults(suiteName: suite))
        let data = try #require(defaults.data(forKey: ClientPreferencesStore.defaultsKey))
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(keys["language"] as? String == "en")
        #expect(keys["chatFontSize"] as? String == "large")
    }

    @Test("ServerProfile 规范化 id 且可编解码")
    func serverProfileNormalizesAndCodable() throws {
        let profile = ServerProfile(id: " Mac-Mini.TS.net. ", address: "Mac-Mini.TS.net", icon: .macMini, displayName: "书房")
        #expect(profile.id == "mac-mini.ts.net")
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: try JSONEncoder().encode(profile))
        #expect(decoded == profile)
        let raw = #"{"id":"MAC-MINI.TS.NET.","address":"Mac-Mini.TS.net","icon":"macMini"}"#
        let normalized = try JSONDecoder().decode(ServerProfile.self, from: Data(raw.utf8))
        #expect(normalized.id == "mac-mini.ts.net")
    }

    @MainActor
    @Test("SnapshotCache.remove 清理指定端点的缓存文件")
    func snapshotCacheRemove() {
        let cache = SnapshotCache(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true))
        let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-remove-\(UUID().uuidString).sock")
        let mirror = EngineMirror()
        mirror.apply(.bots([Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")]))
        cache.save(SnapshotCache.Entry(snapshot: mirror.snapshot(), cursor: EventCursor(epoch: "e", seq: 1)), for: endpoint)
        #expect(cache.load(for: endpoint) != nil)
        cache.remove(for: endpoint)
        #expect(cache.load(for: endpoint) == nil)
    }
}
