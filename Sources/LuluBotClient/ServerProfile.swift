import Foundation
import LuluBotCore
import LuluBotKit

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

public extension ServerProfile {
    /// 规范化并去重服务器配置列表：过滤空白、无效地址与重复项，保持输入顺序
    /// - Parameters:
    ///   - raw: 原始配置列表
    ///   - excludingLocal: 是否排除本机保留标识
    static func normalized(_ raw: [ServerProfile], excludingLocal: Bool = false) -> [ServerProfile] {
        var result: [ServerProfile] = []
        var seen: Set<String> = []
        for item in raw {
            let trimmed = item.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, ServerIdentifier.endpoint(for: trimmed) != nil else { continue }
            let id = ServerIdentifier.normalize(trimmed)
            guard !id.isEmpty, !(excludingLocal && id == ServerIdentifier.local), seen.insert(id).inserted else { continue }
            var profile = item
            profile.id = id
            profile.address = trimmed
            profile.displayName = normalizedDisplayName(profile.displayName, address: trimmed)
            result.append(profile)
        }
        return result
    }

    /// 归一化自定义展示名：去掉首尾空白；空串或与默认展示名一致时视为未自定义（返回 nil）
    static func normalizedDisplayName(_ raw: String?, address: String) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed == ServerIdentifier.displayName(for: address) ? nil : trimmed
    }

    /// 解析服务器展示名称：本机返回本地化名称；远程优先自定义展示名，否则按地址推断默认名
    static func displayTitle(
        for serverId: String,
        address: String? = nil,
        profiles: [ServerProfile] = [],
        pendingDisplayName: String? = nil
    ) -> String {
        let id = ServerIdentifier.normalize(serverId)
        if id == ServerIdentifier.local { return L("本机", "Local") }
        let profile = profiles.first { $0.id == id }
        let resolvedAddress = address ?? profile?.address ?? serverId
        if let custom = normalizedDisplayName(profile?.displayName ?? pendingDisplayName, address: resolvedAddress) {
            return custom
        }
        return ServerIdentifier.displayName(for: resolvedAddress)
    }
}

/// 服务器缓存清理（Mac 与 iOS 共用）：移除服务器后级联清理本地快照、草稿与远程文件缓存
@MainActor
public enum ServerCacheCleanup {
    /// 清理指定连接端点的三级本地缓存
    public static func purge(for endpoint: EngineEndpoint) {
        SnapshotCache.standard.remove(for: endpoint)
        DraftStore.standard.remove(for: endpoint)
        RemoteFiles.clearCache(for: endpoint)
    }
}
