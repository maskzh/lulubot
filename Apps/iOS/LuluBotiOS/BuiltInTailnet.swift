import Foundation
import LuluBotCore
import LuluBotKit
import LuluBotTailnet
import Observation
import os
import UIKit

/// 内置 Tailscale（参照 Rex）：App 自带 tailnet 节点，不装 Tailscale、不开 VPN 也能连 tailnet 上的 server。
/// 开启后连 tailnet 地址（`*.ts.net`、100.64.0.0/10）改走节点在本机开的转发口，其余地址照常直连
@MainActor
@Observable
final class BuiltInTailnet {
    private(set) var isEnabled: Bool
    private(set) var status: TailnetStatus = .disabled
    /// tailnet 上探测到的可用后台服务
    private(set) var servers: [TailnetPeer] = []
    private(set) var isDiscovering = false
    /// 节点刚上线时回调（用于立即重连 server，不等退避）
    @ObservationIgnored var onRunning: (() -> Void)?

    /// 开关的存储键
    private static let enabledKey = "builtInTailnet"
    /// 节点名：设备名-lulubot（没有设备名授权时系统只给「iPhone」）
    private static var hostname: String { TailnetHostname.make(deviceName: UIDevice.current.name) }

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// 状态变化写系统日志，排查连接问题用（`log show --predicate 'category == "tailnet"'`）
    @ObservationIgnored private let logger = Logger(subsystem: "com.maskzh.LuluBot.iOS", category: "tailnet")

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        FrameConnection.tunnel = { host, port, secure in
            // 节点没启动时库返回 0，照常直连
            guard EngineEndpoint.isTailnetHost(host) else { return nil }
            let localPort = withMutableCString(host) { LuluTailnetProxy($0, Int32(port), secure ? 1 : 0) }
            return localPort > 0 ? Int(localPort) : nil
        }
        if isEnabled { start() }
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        enabled ? start() : stop()
    }

    /// 退出登录：节点从 tailnet 移除，随后重新启动等待登录
    func logout() {
        status = .starting
        Task.detached { LuluTailnetLogout() }
    }

    /// 探测 tailnet 上在线设备的 443，能完成握手的就是可用的后台服务
    func discover() async {
        guard case .running = status, !isDiscovering else { return }
        isDiscovering = true
        defer { isDiscovering = false }
        guard let pointer = LuluTailnetPeers() else { return }
        let json = String(cString: pointer)
        LuluTailnetFree(pointer)
        let peers = ((try? JSONDecoder().decode([TailnetPeer].self, from: Data(json.utf8))) ?? []).filter(\.online)
        logger.notice("内置 Tailscale：在线设备 \(peers.map(\.name).joined(separator: ", "), privacy: .public)")
        let endpoints = peers.map { EngineEndpoint.secureWebSocket(host: $0.dnsName, port: EngineEndpoint.secureDefaultPort) }
        let reachable = await ServerProbe.reachable(endpoints, timeout: TailnetDefaults.probeTimeout)
        servers = peers.filter { peer in reachable.contains(.secureWebSocket(host: peer.dnsName, port: EngineEndpoint.secureDefaultPort)) }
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
                try? await Task.sleep(for: TailnetDefaults.statusPollInterval)
            }
        }
    }

    private func stop() {
        pollTask?.cancel()
        pollTask = nil
        LuluTailnetStop()
        status = .disabled
        servers = []
    }

    private func refresh() {
        guard let pointer = LuluTailnetStatus() else { return }
        defer { LuluTailnetFree(pointer) }
        guard let next = TailnetStatus(statusLine: String(cString: pointer)), next != status else { return }
        let wasRunning = if case .running = status { true } else { false }
        status = next
        logger.notice("内置 Tailscale：\(String(describing: next), privacy: .public)")
        if case .running = next, !wasRunning {
            onRunning?()
            Task { await discover() }
        }
    }
}

/// Go 导出的函数参数是 `char*`：把字符串复制成可变 C 字符串，调用期间有效（库内会自行拷贝）
private func withMutableCString<T>(_ text: String, _ body: (UnsafeMutablePointer<CChar>) -> T) -> T {
    var chars = Array(text.utf8CString)
    return chars.withUnsafeMutableBufferPointer { body($0.baseAddress!) }
}
