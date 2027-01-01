import Foundation

/// Tailscale 相关常量（Mac 独立节点、iOS 内置节点与客户端共用，集中在这里）
public enum TailnetDefaults {
    /// 节点名后缀：节点名为「设备名-lulubot」
    public static let hostnameSuffix = "lulubot"
    /// tailnet 节点的 MagicDNS 域名后缀
    public static let magicDNSSuffix = ".ts.net"
    /// Mac 独立节点的辅助进程文件名
    public static let helperExecutableName = "lulubot-tailnet"
    /// 辅助进程意外退出后重启的等待时间
    public static let helperRestartDelay: Duration = .seconds(5)
    /// 设置页开着时查询节点状态的间隔
    public static let statusPollInterval: Duration = .seconds(2)
    /// iOS 内置节点启动中查询状态的间隔（尽快发现上线，立即连 server）
    public static let startingPollInterval: Duration = .milliseconds(500)
    /// 探测单台设备上后台服务的时限
    public static let probeTimeout: Duration = .seconds(5)
}

/// Tailscale 节点的状态（Mac 托管的独立节点与 iOS 内置节点共用）
public enum TailnetStatus: Codable, Equatable, Sendable {
    case disabled
    case starting
    /// 需要在浏览器里批准节点加入 tailnet
    case needsLogin(authURL: String)
    /// 已上线，客户端可用其域名连接
    case running(TailnetNodeInfo)
    case failed(String)

    private enum CodingKeys: String, CodingKey {
        case state
        case authURL
        case dnsName
        case address
        case keyExpiry
        case relay
        case peerCount
        case message
    }

    /// 节点状态标识：未启用
    private static let disabledState = "disabled"
    /// 节点状态标识：启动中
    private static let startingState = "starting"
    /// 节点状态标识：待登录
    private static let needsLoginState = "needsLogin"
    /// 节点状态标识：运行中
    private static let runningState = "running"
    /// 节点状态标识：失败
    private static let failedState = "failed"
    /// 兼容辅助进程输出的错误状态名
    private static let errorState = "error"

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let state = try c.decode(String.self, forKey: .state)
        switch state {
        case Self.disabledState:
            self = .disabled
        case Self.startingState:
            self = .starting
        case Self.needsLoginState:
            self = .needsLogin(authURL: try c.decode(String.self, forKey: .authURL))
        case Self.runningState:
            self = .running(TailnetNodeInfo(
                dnsName: try c.decode(String.self, forKey: .dnsName),
                address: try c.decodeIfPresent(String.self, forKey: .address),
                keyExpiry: try c.decodeIfPresent(Date.self, forKey: .keyExpiry),
                relay: try c.decodeIfPresent(String.self, forKey: .relay),
                peerCount: try c.decodeIfPresent(Int.self, forKey: .peerCount)
            ))
        case Self.failedState, Self.errorState:
            self = .failed(try c.decodeIfPresent(String.self, forKey: .message) ?? "")
        default:
            self = .disabled
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .disabled:
            try c.encode(Self.disabledState, forKey: .state)
        case .starting:
            try c.encode(Self.startingState, forKey: .state)
        case .needsLogin(let authURL):
            try c.encode(Self.needsLoginState, forKey: .state)
            try c.encode(authURL, forKey: .authURL)
        case .running(let info):
            try c.encode(Self.runningState, forKey: .state)
            try c.encode(info.dnsName, forKey: .dnsName)
            try c.encodeIfPresent(info.address, forKey: .address)
            try c.encodeIfPresent(info.keyExpiry, forKey: .keyExpiry)
            try c.encodeIfPresent(info.relay, forKey: .relay)
            try c.encodeIfPresent(info.peerCount, forKey: .peerCount)
        case .failed(let message):
            try c.encode(Self.failedState, forKey: .state)
            try c.encode(message, forKey: .message)
        }
    }

    /// 解析节点报告的一行状态 JSON（Mac 辅助进程的 stdout 与 iOS 静态库的状态查询同一格式），无法识别时返回 nil
    public init?(statusLine line: String) {
        guard let data = line.data(using: .utf8),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = fields["state"] as? String else { return nil }
        switch state {
        case "disabled": self = .disabled
        case "starting": self = .starting
        case "needsLogin":
            guard let authURL = fields["authURL"] as? String else { return nil }
            self = .needsLogin(authURL: authURL)
        case "running":
            guard let dnsName = fields["dnsName"] as? String else { return nil }
            let relay = (fields["relay"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            let keyExpiry = (fields["keyExpiry"] as? String).flatMap { try? Date($0, strategy: .iso8601) }
            self = .running(TailnetNodeInfo(
                dnsName: dnsName, address: fields["address"] as? String, keyExpiry: keyExpiry, relay: relay, peerCount: fields["peers"] as? Int
            ))
        case "error": self = .failed(fields["message"] as? String ?? "")
        default: return nil
        }
    }

    /// 节点卡片标题
    public var title: String {
        switch self {
        case .disabled: return L("未启用", "Off")
        case .starting: return L("正在连接…", "Connecting…")
        case .needsLogin: return L("需要登录 Tailscale", "Sign In to Tailscale")
        case .running: return L("已登录 Tailscale", "Signed in to Tailscale")
        case .failed: return L("连接失败", "Connection Failed")
        }
    }

    /// 节点卡片副标题：运行中为域名，出错为原因
    public var subtitle: String? {
        switch self {
        case .needsLogin: return L("在浏览器中完成登录", "Finish signing in in your browser")
        case .running(let info): return info.dnsName
        case .failed(let message): return message
        case .disabled, .starting: return nil
        }
    }
}

/// Tailscale 节点名：设备名 + lulubot（Mac 独立节点与 iOS 内置节点共用规则）
public enum TailnetHostname {
    /// 设备名转成小写、空格与符号换成连字符、去掉撇号与非英文字符，再接 `-lulubot`
    public static func make(deviceName: String) -> String {
        var words: [String] = []
        var current = ""
        for character in deviceName.lowercased() where character != "'" && character != "’" {
            if character.isASCII, character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                words.append(current)
                current = ""
            }
        }
        if !current.isEmpty { words.append(current) }
        // 设备名里已有 lulubot 时不重复
        return (words.filter { $0 != TailnetDefaults.hostnameSuffix } + [TailnetDefaults.hostnameSuffix]).joined(separator: "-")
    }

    #if os(macOS)
    /// 本机电脑名生成的默认节点名（设置里机器名留空时用）
    public static var thisMac: String { make(deviceName: Host.current().localizedName ?? "") }
    #endif
}

/// tailnet 里的其他设备（iOS 内置节点据此探测可用的后台服务）
public struct TailnetPeer: Codable, Equatable, Sendable, Identifiable {
    public var name: String
    public var dnsName: String
    public var address: String?
    public var online: Bool
    /// 对方系统（macOS、iOS 等）
    public var os: String?
    /// 是否点对点直连（否则经 DERP 中继）
    public var direct: Bool?
    /// 对方所在的 DERP 中继区域
    public var relay: String?

    public var id: String { dnsName }

    public init(name: String, dnsName: String, address: String? = nil, online: Bool, os: String? = nil, direct: Bool? = nil, relay: String? = nil) {
        self.name = name
        self.dnsName = dnsName
        self.address = address
        self.online = online
        self.os = os
        self.direct = direct
        self.relay = relay
    }

    /// 列表第二行：系统 · 地址 · 直连或经哪个中继，缺的项跳过，全缺时为 nil
    public var detail: String? {
        let path: String? = switch direct {
        case true?: L("直连", "Direct")
        case false?: relay.map { L("经 \($0) 中继", "Relayed via \($0)") }
        case nil: nil
        }
        let parts = [os, address, path].compactMap { $0?.isEmpty == false ? $0 : nil }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    /// 还没选过服务端、且只找到一台时自动选它（第一次用不必知道要点选）
    public static func autoSelected(from servers: [TailnetPeer], currentAddress: String) -> TailnetPeer? {
        guard currentAddress.trimmingCharacters(in: .whitespaces).isEmpty, servers.count == 1 else { return nil }
        return servers.first
    }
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

/// iOS 内置节点的网络路径跟踪：默认网卡切换（WiFi / 蜂窝互切）或断网后恢复时，需要通知节点重绑网卡
public struct TailnetPathTracker: Sendable {
    private var lastInterface: String?
    private var wasSatisfied = false
    private var hasBaseline = false

    public init() {}

    /// 记录一次系统路径更新，返回需要通知节点的新默认网卡名；首次路径只作基准，无需通知时返回 nil
    public mutating func update(isSatisfied: Bool, interfaceName: String?) -> String? {
        defer { wasSatisfied = isSatisfied }
        guard isSatisfied, let interfaceName else { return nil }
        let isFirst = !hasBaseline
        let changed = interfaceName != lastInterface || !wasSatisfied
        hasBaseline = true
        lastInterface = interfaceName
        return !isFirst && changed ? interfaceName : nil
    }
}
