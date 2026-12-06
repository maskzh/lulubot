import Foundation

/// 远程访问方式（远程访问开关打开时生效）
public enum RemoteAccessMethod: String, Codable, CaseIterable, Sendable, Identifiable {
    /// 经本机 VPN（sing-box / 系统 Tailscale）转发：server 在回环与本机 Tailscale 地址上监听
    case localVPN
    /// 独立 Tailscale 节点：lulubot-tailnet 以自己的节点在 443 上提供 HTTPS，转给回环监听
    case tailnetNode

    public var id: String { rawValue }

    /// 不认识的值（新版本写入的方式）按本机 VPN 转发处理
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = RemoteAccessMethod(rawValue: raw) ?? .localVPN
    }
}

/// 独立 Tailscale 节点的状态（Mac 设置页显示）
public enum TailnetStatus: Codable, Equatable, Sendable {
    case disabled
    case starting
    /// 需要在浏览器里批准节点加入 tailnet
    case needsLogin(authURL: String)
    /// 已上线，客户端可用其域名连接
    case running(TailnetNodeInfo)
    case failed(String)
}

/// 运行中节点的连接详情
public struct TailnetNodeInfo: Codable, Equatable, Sendable {
    public var dnsName: String
    /// 节点的 tailnet IPv4 地址
    public var address: String?
    /// 登录过期时间（关闭了过期的节点为 nil）
    public var keyExpiry: Date?
    /// 当前使用的 DERP 中继
    public var relay: String?
    /// 能看到的其他设备数
    public var peerCount: Int?

    public init(dnsName: String, address: String? = nil, keyExpiry: Date? = nil, relay: String? = nil, peerCount: Int? = nil) {
        self.dnsName = dnsName
        self.address = address
        self.keyExpiry = keyExpiry
        self.relay = relay
        self.peerCount = peerCount
    }
}
