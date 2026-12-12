#if os(macOS)
import Foundation
import Security

/// macOS 登录钥匙串实现：普通密码项（kSecClassGenericPassword），不使用 data protection keychain
public struct KeychainSecretStore: SecretStore {
    /// 钥匙串 service：App bundle id 前缀 + ".secrets"
    public static let service = "com.maskzh.LuluBot.secrets"

    public init() {}

    /// 项的基础查询条件（service + account）
    private func query(for name: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: name,
        ]
    }

    public func storedValue(named name: String) throws -> String? {
        var query = query(for: name)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError.status(status) }
        return String(data: data, encoding: .utf8)
    }

    public func storeValue(_ value: String?, named name: String) throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else {
            let status = SecItemDelete(query(for: name) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
            return
        }
        let data = Data(trimmed.utf8)
        let updateStatus = SecItemUpdate(
            query(for: name) as CFDictionary,
            [kSecValueData as String: data] as CFDictionary
        )
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw KeychainError.status(updateStatus) }
        var attributes = query(for: name)
        attributes[kSecValueData as String] = data
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        guard addStatus == errSecSuccess else { throw KeychainError.status(addStatus) }
    }
}

/// 钥匙串操作失败（只带系统状态码，不含密钥）
public enum KeychainError: LocalizedError {
    case status(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .status(let status):
            return L("钥匙串操作失败：\(status)", "Keychain operation failed: \(status)")
        }
    }
}
#endif
