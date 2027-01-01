import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotTailnet
import Network
import Observation
import os
import UIKit

/// 内置 Tailscale（参照 Rex）：App 自带 tailnet 节点，不装 Tailscale、不开 VPN 也能连 tailnet 上的 server。
/// 一直开启（设置里不开放开关），登录后连 tailnet 地址（`*.ts.net`、100.64.0.0/10）改走节点在本机开的转发口，其余地址照常直连
@MainActor
@Observable
final class BuiltInTailnet {
    private(set) var status: TailnetStatus = .starting
    /// tailnet 上探测到的可用后台服务
    private(set) var servers: [TailnetPeer] = []
    private(set) var isDiscovering = false
    /// 是否已完成过至少一次主动探测（未探测前不把已保存的在线服务器误标为「本次未发现」）
    private(set) var hasDiscovered = false
    /// tailnet 上全部设备的当前信息（系统、连接路径等），随状态轮询刷新，列表第二行用
    private(set) var peers: [TailnetPeer] = []
    /// 节点刚上线时回调（用于立即重连 server，不等退避）
    @ObservationIgnored var onRunning: (() -> Void)?
    /// 系统网络切换（WiFi / 蜂窝互切、断网恢复）并已通知节点重绑后回调（用于立即重连 server）
    @ObservationIgnored var onNetworkChanged: (() -> Void)?
    /// 每次查找到可用后台服务后回调（用于第一次使用时自动选上唯一的一台）
    @ObservationIgnored var onDiscovered: (([TailnetPeer]) -> Void)?
    /// 节点名：设备名-lulubot（没有设备名授权时系统只给「iPhone」）
    private static var hostname: String { TailnetHostname.make(deviceName: UIDevice.current.name) }

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// 监听系统网络路径：官方 iOS 客户端同样靠 App 侧把默认网卡变化推给节点，节点自己感知不到
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var pathTracker = TailnetPathTracker()
    /// 状态变化写系统日志，排查连接问题用（`log show --predicate 'category == "tailnet"'`）
    @ObservationIgnored private let logger = Logger(subsystem: "com.maskzh.LuluBot.iOS", category: "tailnet")

    init() {
        FrameConnection.tunnel = { host, port, secure in
            // 节点没启动时库返回 0，照常直连
            guard EngineEndpoint.isTailnetHost(host) else { return nil }
            let localPort = withMutableCString(host) { LuluTailnetProxy($0, Int32(port), secure ? 1 : 0) }
            return localPort > 0 ? Int(localPort) : nil
        }
        start()
        startPathMonitor()
    }

    /// 退出登录：节点从 tailnet 移除，随后重新启动等待登录
    func logout() {
        status = .starting
        Task.detached { LuluTailnetLogout() }
    }

    /// 回到前台时调用：锁屏挂起后本机转发口已被系统作废，全部关掉，下次连接按需重开
    func resume() {
        LuluTailnetResetProxies()
    }

    /// 探测 tailnet 上在线设备的 443，能完成握手的就是可用的后台服务
    func discover() async {
        guard case .running = status, !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        let peers = Self.loadPeers().filter(\.online)
        logger.notice("内置 Tailscale：在线设备 \(peers.map(\.name).joined(separator: ", "), privacy: .public)")
        let endpoints = peers.map { EngineEndpoint.secureWebSocket(host: $0.dnsName, port: EngineEndpoint.secureDefaultPort) }
        let reachable = await ServerProbe.reachable(endpoints, timeout: TailnetDefaults.probeTimeout)
        servers = peers.filter { peer in reachable.contains(.secureWebSocket(host: peer.dnsName, port: EngineEndpoint.secureDefaultPort)) }
        hasDiscovered = true
        onDiscovered?(servers)
    }

    private func start() {
        let directory = URL.applicationSupportDirectory.appendingPathComponent("tailnet", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        withMutableCString(directory.path) { path in
            withMutableCString(Self.hostname) { LuluTailnetStart(path, $0) }
        }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.refresh()
                let isRunning = if case .running? = self?.status { true } else { false }
                try? await Task.sleep(for: isRunning ? TailnetDefaults.statusPollInterval : TailnetDefaults.startingPollInterval)
            }
        }
    }

    private func startPathMonitor() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let isSatisfied = path.status == .satisfied
            let interfaceName = path.availableInterfaces.first?.name
            Task { @MainActor [weak self] in
                self?.handlePathUpdate(isSatisfied: isSatisfied, interfaceName: interfaceName)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.maskzh.LuluBot.iOS.tailnet-path"))
    }

    /// 默认网卡切换或断网恢复：通知节点重绑网卡并关掉旧网络上的转发口，再让上层重连 server
    private func handlePathUpdate(isSatisfied: Bool, interfaceName: String?) {
        guard let name = pathTracker.update(isSatisfied: isSatisfied, interfaceName: interfaceName) else { return }
        logger.notice("内置 Tailscale：网络切换到 \(name, privacy: .public)")
        withMutableCString(name) { LuluTailnetNetworkChanged($0) }
        onNetworkChanged?()
    }

    /// 读节点里的设备列表（本机状态，不走网络）
    private static func loadPeers() -> [TailnetPeer] {
        guard let pointer = LuluTailnetPeers() else { return [] }
        defer { LuluTailnetFree(pointer) }
        return (try? JSONDecoder().decode([TailnetPeer].self, from: Data(String(cString: pointer).utf8))) ?? []
    }

    private func refresh() {
        if case .running = status {
            let next = Self.loadPeers()
            if next != peers { peers = next }
        }
        guard let pointer = LuluTailnetStatus() else { return }
        defer { LuluTailnetFree(pointer) }
        guard let next = TailnetStatus(statusLine: String(cString: pointer)), next != status else { return }
        let wasRunning = if case .running = status { true } else { false }
        status = next
        logger.notice("内置 Tailscale：\(String(describing: next), privacy: .public)")
        if case .running = next, !wasRunning {
            onRunning?()
        }
    }
}

/// Go 导出的函数参数是 `char*`：把字符串复制成可变 C 字符串，调用期间有效（库内会自行拷贝）
private func withMutableCString<T>(_ text: String, _ body: (UnsafeMutablePointer<CChar>) -> T) -> T {
    var chars = Array(text.utf8CString)
    return chars.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
