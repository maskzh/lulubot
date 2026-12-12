import Foundation
import Testing
@testable import LuluBotCore

@Suite("密钥存储")
struct SecretsTests {
    @Test("写入去掉首尾空白，状态来源为钥匙串")
    func writesTrimmedValue() throws {
        let store = InMemorySecretStore()
        let secrets = Secrets(store: store, environment: [:])
        try secrets.set("  sk-abc\n", named: SecretName.deepseekAPIKey)
        #expect(try store.storedValue(named: SecretName.deepseekAPIKey) == "sk-abc")
        #expect(secrets.value(named: SecretName.deepseekAPIKey) == "sk-abc")
        #expect(secrets.status(named: SecretName.deepseekAPIKey) == SecretStatus(isConfigured: true, source: .keychain))
    }

    @Test("nil 与空白串都清除")
    func clearsWithNilOrBlank() throws {
        let store = InMemorySecretStore()
        let secrets = Secrets(store: store, environment: [:])
        for clearValue in [nil, "", "   \n"] as [String?] {
            try secrets.set("sk-abc", named: SecretName.deepseekAPIKey)
            try secrets.set(clearValue, named: SecretName.deepseekAPIKey)
            #expect(try store.storedValue(named: SecretName.deepseekAPIKey) == nil)
            #expect(secrets.status(named: SecretName.deepseekAPIKey) == .notConfigured)
        }
    }

    @Test("环境变量优先于存储，空白环境变量不算配置")
    func environmentOverridesStore() {
        let store = InMemorySecretStore([SecretName.deepseekAPIKey: "sk-store"])
        #expect(
            Secrets(store: store, environment: [SecretName.deepseekAPIKey: "sk-env"])
                .status(named: SecretName.deepseekAPIKey) == SecretStatus(isConfigured: true, source: .environment)
        )
        let blankEnv = Secrets(store: store, environment: [SecretName.deepseekAPIKey: "  "])
        #expect(blankEnv.status(named: SecretName.deepseekAPIKey) == SecretStatus(isConfigured: true, source: .keychain))
        #expect(blankEnv.value(named: SecretName.deepseekAPIKey) == "sk-store")
    }

    @Test("状态编码后不含密钥明文")
    func statusDoesNotContainSecret() throws {
        let store = InMemorySecretStore([SecretName.deepseekAPIKey: "sk-super-secret"])
        let status = Secrets(store: store, environment: [:]).status(named: SecretName.deepseekAPIKey)
        let json = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        #expect(!json.contains("sk-super-secret"))
    }

    @Test("白名单外的名字不可写，状态恒为未配置")
    func rejectsUnknownName() {
        let secrets = Secrets(store: InMemorySecretStore(), environment: [:])
        #expect(throws: SecretError.unsupportedName("OTHER_SECRET")) {
            try secrets.set("x", named: "OTHER_SECRET")
        }
        #expect(secrets.status(named: "OTHER_SECRET") == .notConfigured)
    }
}
