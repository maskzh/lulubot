import Foundation
import Security

/// 分享扩展与主 App 交接的附件（经共享钥匙串传递，兼容个人开发者账号）；
/// 链接用 `.url` 类型、data 里存网址字符串，其余类型 data 是文件内容
struct PendingShareAttachment: Codable, Equatable, Sendable {
    /// 对应 `ContextAttachment.Kind.rawValue`（不依赖 LuluBotCore，方便 Widget 扩展共用本文件）
    let kindRawValue: String
    let displayName: String
    let data: Data
}

/// 分享扩展排队的分享内容：由主 App 取出后放进目标会话的输入框（不自动发送）
struct PendingShare: Codable, Identifiable, Equatable, Sendable {
    let id: String
    /// 分享面板顶部点选的 Bot 会话 ID；普通入口分享时为空，由主 App 回退到最近打开的会话
    let conversationId: String?
    let text: String
    let attachments: [PendingShareAttachment]
}

/// 分享交接的体积限制与 URL 约定
enum PendingShareConfig {
    /// 拉起主 App 处理分享内容的 URL Scheme
    static let urlScheme = "lulubot"
    /// 拉起主 App 处理分享的 URL host
    static let shareHost = "share"
    /// 单附件写入共享钥匙串的最大字节数（2 MB，兼顾截图与钥匙串上限）
    static let maxAttachmentBytes = 2 * 1024 * 1024

    /// 拉起主 App 处理分享的深链（内容已在共享队列里，落到哪个会话由主 App 结合分享意图与最近会话决定）
    static var shareURL: URL? {
        var components = URLComponents()
        components.scheme = urlScheme
        components.host = shareHost
        return components.url
    }

    /// 是否为拉起主 App 处理分享的深链
    static func isShare(_ url: URL) -> Bool {
        url.scheme == urlScheme && url.host == shareHost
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
    /// 最近打开的会话的条目名（分享内容默认落到这里）
    private static let lastConversationAccount = "lastConversationId"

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

    /// 最近打开的会话 ID：主 App 进入聊天页时写入，分享内容优先落到这个会话
    static var lastConversationId: String? {
        get { read(lastConversationAccount).flatMap { String(data: $0, encoding: .utf8) } }
        set {
            guard let newValue, !newValue.isEmpty else {
                SecItemDelete(query(lastConversationAccount) as CFDictionary)
                return
            }
            write(Data(newValue.utf8), to: lastConversationAccount)
        }
    }

    /// 追加一条待主 App 落进草稿的分享内容；返回是否成功写入钥匙串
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
