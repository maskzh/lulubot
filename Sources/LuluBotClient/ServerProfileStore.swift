import Foundation

/// 多服务器配置持久化（基于 UserDefaults 单 key JSON，可供测试注入独立 suiteName）
public struct ServerProfileStore: @unchecked Sendable {
    /// UserDefaults 中保存服务器配置列表的键名
    public static let defaultsKey = "LuluBotServerProfiles"

    private let defaults: UserDefaults

    public init(suiteName: String? = nil) {
        if let suiteName, let custom = UserDefaults(suiteName: suiteName) {
            defaults = custom
        } else {
            defaults = .standard
        }
    }

    /// 读取已保存的服务器配置；未保存或解码失败时返回空列表
    public func load() -> [ServerProfile] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([ServerProfile].self, from: data) else {
            return []
        }
        return decoded
    }

    /// 以单 key JSON 写入服务器配置列表
    public func save(_ profiles: [ServerProfile]) {
        guard let data = try? JSONEncoder().encode(profiles) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
