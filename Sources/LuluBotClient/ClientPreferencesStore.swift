import Foundation
import LuluBotCore

/// 客户端本地偏好存取（基于 UserDefaults，单 key JSON 编码，可供测试注入独立 suiteName）
public struct ClientPreferencesStore: @unchecked Sendable {
    /// UserDefaults 中保存全部本地偏好的键名
    public static let defaultsKey = "LuluBotClientPreferences"

    private let defaults: UserDefaults

    public init(suiteName: String? = nil) {
        if let suiteName, let custom = UserDefaults(suiteName: suiteName) {
            defaults = custom
        } else {
            defaults = .standard
        }
    }

    /// 读取本地偏好，尚未保存或解码失败时返回默认值
    public func load() -> ClientPreferences {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode(ClientPreferences.self, from: data) else {
            return ClientPreferences()
        }
        return decoded
    }

    /// 以单 key JSON 写入本地偏好
    public func save(_ preferences: ClientPreferences) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}
