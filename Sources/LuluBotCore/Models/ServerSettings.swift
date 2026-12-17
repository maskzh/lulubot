import Foundation

/// 服务端持久化的非敏感配置（仅远程访问开关与 Bark 推送总开关，随 Protocol v10 同步）
public struct ServerSettings: Codable, Equatable, Sendable {
    /// 远程访问：打开后 server 托管独立 Tailscale 节点，手机经 tailnet 连接（访问控制交给 tailnet ACL）
    public var enableRemoteAccess: Bool
    /// Bark iOS 推送开关（默认关闭）
    public var barkPushEnabled: Bool

    public init(enableRemoteAccess: Bool = false, barkPushEnabled: Bool = false) {
        self.enableRemoteAccess = enableRemoteAccess
        self.barkPushEnabled = barkPushEnabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enableRemoteAccess = try c.decodeIfPresent(Bool.self, forKey: .enableRemoteAccess) ?? false
        barkPushEnabled = try c.decodeIfPresent(Bool.self, forKey: .barkPushEnabled) ?? false
    }
}
