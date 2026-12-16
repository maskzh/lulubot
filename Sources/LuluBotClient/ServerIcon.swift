import Foundation
import LuluBotCore

/// 服务器展示图标（Mac 与 iOS 共用）：区分 MacBook、桌面 Mac、Mac mini、Mac Studio 与各类 Linux/云端服务器
public enum ServerIcon: String, Codable, CaseIterable, Identifiable, Sendable {
    /// MacBook 笔记本
    case laptop
    /// iMac / 桌面设备
    case desktop
    /// Mac mini
    case macMini
    /// Mac Studio
    case macStudio
    /// 机架服务器 / Linux 主机
    case server
    /// 云主机
    case cloud
    /// 终端 / 开发机
    case terminal
    /// 通用远程节点
    case globe

    public var id: String { rawValue }

    /// 对应的 SF Symbol 名称
    public var symbolName: String {
        switch self {
        case .laptop: "laptopcomputer"
        case .desktop: "desktopcomputer"
        case .macMini: "macmini"
        case .macStudio: "macstudio"
        case .server: "server.rack"
        case .cloud: "cloud"
        case .terminal: "terminal"
        case .globe: "globe"
        }
    }

    /// 展示标签（图标选择器用）
    public var label: String {
        switch self {
        case .laptop: "MacBook"
        case .desktop: L("桌面", "Desktop")
        case .macMini: "Mac mini"
        case .macStudio: "Mac Studio"
        case .server: L("服务器", "Server")
        case .cloud: L("云端", "Cloud")
        case .terminal: L("开发机", "Dev Box")
        case .globe: L("远程", "Remote")
        }
    }

    /// 按系统类型与地址推断默认图标：未手动设置时自动匹配 Mac 机型或 Linux 服务器
    public static func defaultIcon(for os: String?, address: String) -> ServerIcon {
        let lowerOS = os?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let lowerAddr = ServerIdentifier.normalize(address)
        if lowerAddr.contains("mac-studio") || lowerAddr.contains("macstudio") || lowerAddr.contains("studio") {
            return .macStudio
        }
        if lowerAddr.contains("mac-mini") || lowerAddr.contains("macmini") || lowerAddr.contains("mini") {
            return .macMini
        }
        if lowerAddr.contains("imac") {
            return .desktop
        }
        if lowerAddr == ServerIdentifier.local
            || lowerOS.contains("mac")
            || lowerOS.contains("darwin")
            || lowerAddr.contains("macbook") {
            return .laptop
        }
        if lowerOS.contains("linux")
            || lowerAddr.contains("relay")
            || lowerAddr.contains("server")
            || lowerAddr.contains("vps") {
            return .server
        }
        return .server
    }
}
