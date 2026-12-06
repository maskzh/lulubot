import Foundation
import Security

/// 分享扩展与主 App 交接的待发送附件（经共享钥匙串传递，兼容个人开发者账号）
struct PendingShareAttachment: Codable, Equatable, Sendable {
    /// 对应 `ContextAttachment.Kind.rawValue`（不依赖 LuluBotCore，方便 Widget 扩展共用本文件）
    let kindRawValue: String
    let displayName: String
    let data: Data
}

/// 分享扩展排队的待发送消息：由主 App 拉起并连上 server 后统一经 `sendDraft` 发出
struct PendingShare: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let conversationId: String
    let text: String
    let attachments: [PendingShareAttachment]
}

/// 分享交接的体积限制与 URL 约定
enum PendingShareConfig {
    /// 拉起主 App 立即发送分享内容的 URL Scheme
    static let urlScheme = "lulubot"
    /// 拉起主 App 处理分享的 URL host
    static let shareHost = "share"
    /// 单附件写入共享钥匙串的最大字节数（2 MB，兼顾截图与钥匙串上限）
    static let maxAttachmentBytes = 2 * 1024 * 1024
    /// 超限图片转 JPEG 压缩的品质
    static let imageCompressionQuality: CGFloat = 0.75

    /// 构造拉起主 App 并跳到目标会话的深链
    static func openURL(for conversationId: String) -> URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = shareHost
        components.path = "/\(conversationId)"
        return components.url
    }

    /// 从拉起 URL 解析目标会话 ID
    static func conversationId(from url: URL) -> String? {
        guard url.scheme == urlScheme, url.host == shareHost else { return nil }
        let id = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return id.isEmpty ? nil : id
    }
}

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
    /// 分享扩展待发送队列的条目名
    private static let pendingSharesAccount = "pendingShares"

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

    /// 追加一条待主 App 发送的分享消息；返回是否成功写入钥匙串
    @discardableResult
    static func enqueuePendingShare(_ item: PendingShare) -> Bool {
        var items = pendingShares()
        items.append(item)
        guard let data = try? JSONEncoder().encode(items) else { return false }
        return write(data, to: pendingSharesAccount)
    }

    /// 取出全部待发送分享并清空队列
    static func drainPendingShares() -> [PendingShare] {
        let items = pendingShares()
        guard !items.isEmpty else { return [] }
        SecItemDelete(query(pendingSharesAccount) as CFDictionary)
        return items
    }

    /// 当前排队的待发送分享列表
    static func pendingShares() -> [PendingShare] {
        guard let data = read(pendingSharesAccount) else { return [] }
        return (try? JSONDecoder().decode([PendingShare].self, from: data)) ?? []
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

    @discardableResult
    private static func write(_ data: Data, to account: String) -> Bool {
        let status = SecItemUpdate(query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query(account)
        item[kSecValueData as String] = data
        // 锁屏时控制中心也要读到
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
