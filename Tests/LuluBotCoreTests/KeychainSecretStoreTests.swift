#if os(macOS)
import Foundation
import Testing
@testable import LuluBotCore

@Suite("钥匙串密钥存储（真实钥匙串集成，默认跳过）")
struct KeychainSecretStoreTests {
    @Test("读写、覆盖与删除", .enabled(if: ProcessInfo.processInfo.environment["LULUBOT_KEYCHAIN_TESTS"] == "1"))
    func roundTrips() throws {
        let store = KeychainSecretStore()
        // 用随机名字，避免碰到真实的密钥项
        let name = "LULUBOT_KEYCHAIN_TEST_\(UUID().uuidString)"
        defer { try? store.storeValue(nil, named: name) }
        #expect(try store.storedValue(named: name) == nil)
        try store.storeValue("sk-one", named: name)
        #expect(try store.storedValue(named: name) == "sk-one")
        try store.storeValue("sk-two", named: name)
        #expect(try store.storedValue(named: name) == "sk-two")
        try store.storeValue(nil, named: name)
        #expect(try store.storedValue(named: name) == nil)
    }
}
#endif
