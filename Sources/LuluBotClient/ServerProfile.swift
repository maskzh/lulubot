import Foundation
import LuluBotCore

/// 多服务器注册表中的一台服务器配置（id 为规范化 serverId）
public struct ServerProfile: Codable, Equatable, Hashable, Sendable, Identifiable {
    /// 规范化后的服务器标识
    public var id: String
    /// 用户配置的服务器地址
    public var address: String
    /// 展示图标
    public var icon: ServerIcon
    /// 自定义展示名；为空时按地址推断
    public var displayName: String?

    public init(id: String, address: String, icon: ServerIcon, displayName: String? = nil) {
        self.id = ServerIdentifier.normalize(id)
        self.address = address
        self.icon = icon
        self.displayName = displayName
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case address
        case icon
        case displayName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            address: try c.decode(String.self, forKey: .address),
            icon: try c.decode(ServerIcon.self, forKey: .icon),
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName)
        )
    }
}
