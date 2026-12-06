import Foundation
import Security

/// 分享与控制中心用到的会话条目：App 在会话列表变化时写入共享存储，扩展直接读取（不必等连上 server）
struct ConversationShortcut: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let isGroup: Bool
    /// 渲染好的头像 PNG（与 App 内头像同一画法）
    let avatar: Data?
}

/// App 与扩展（分享、控制中心）共用的数据：服务器地址与会话列表。
/// 存在共享钥匙串组里（entitlements 的第一个组即默认组），个人开发者账号也能用，不依赖 App Group
enum SharedStore {
    /// 钥匙串条目的服务名
    private static let service = "com.maskzh.LuluBot.shared"
    /// 服务器地址的条目名（旧版本存在 App 自己的 UserDefaults 同名键里，读不到时回落）
    private static let addressAccount = "serverAddress"
    /// 会话列表的条目名
    private static let conversationsAccount = "conversations"

    static var serverAddress: String {
        get {
            read(addressAccount).flatMap { String(data: $0, encoding: .utf8) }
                ?? UserDefaults.standard.string(forKey: addressAccount) ?? ""
        }
        set { write(Data(newValue.utf8), to: addressAccount) }
    }

    /// 会话列表（按侧栏顺序）
    static func conversations() -> [ConversationShortcut] {
        guard let data = read(conversationsAccount) else { return [] }
        return (try? JSONDecoder().decode([ConversationShortcut].self, from: data)) ?? []
    }

    static func saveConversations(_ items: [ConversationShortcut]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        write(data, to: conversationsAccount)
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    private static func read(_ account: String) -> Data? {
        var request = query(account)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func write(_ data: Data, to account: String) {
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        guard status == errSecItemNotFound else { return }
        var item = query(account)
        item[kSecValueData as String] = data
        // 锁屏时控制中心也要读到
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(item as CFDictionary, nil)
    }
}
