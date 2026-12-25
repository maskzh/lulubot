import Foundation
import LuluBotCore
import LuluBotKit

/// 服务器标识工具（Mac 与 iOS 共用）：规范化 serverId 与生成展示名
public enum ServerIdentifier {
    /// 本机 server 的保留标识（Mac 本机连接使用）
    public static let local = "local"

    /// 规范化 serverId：去首尾空白、转小写、去掉末尾的点
    public static func normalize(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    /// 解析服务器地址为连接端点：本机走 unix socket，远程解析 host:port
    public static func endpoint(for address: String) -> EngineEndpoint? {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if normalize(trimmed) == local {
            return .unix(path: EngineProtocol.socketURL().path)
        }
        return EngineEndpoint.webSocket(parsing: trimmed, defaultPort: EngineProtocol.defaultPort)
    }

    /// 展示名：本机返回本地化的「本机 / Local」；远程取 host 第一段（去掉端口与域名后缀），为空时回退原地址
    public static func displayName(for address: String) -> String {
        let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalize(raw) == local {
            return L("本机", "Local")
        }
        var host = raw
        if let schemeRange = host.range(of: "://") {
            host = String(host[schemeRange.upperBound...])
        }
        if let slash = host.firstIndex(of: "/") {
            host = String(host[..<slash])
        }
        if host.hasPrefix("[") {
            if let close = host.firstIndex(of: "]") {
                host = String(host[host.index(after: host.startIndex)..<close])
            }
        } else if let colon = host.firstIndex(of: ":") {
            host = String(host[..<colon])
        }
        while host.hasSuffix(".") { host.removeLast() }
        host = host.lowercased()
        let segments = host.split(separator: ".")
        // IPv4 地址保留完整数字段，不截断成首段（如 100.64.0.2 不显示为 100）
        if segments.count == 4, segments.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) {
            return host
        }
        let firstSegment = segments.first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return firstSegment.isEmpty ? raw : firstSegment
    }
}
