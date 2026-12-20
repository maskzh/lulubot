import Foundation
import LuluBotCore
import LuluBotKit

extension EngineSession {
    /// 将网页 / 生成内容引用解析为可供内置 `WKWebView`、图片与视频加载的 HTTP/HTTPS 地址：
    /// - 本机 Mac：走 `http://127.0.0.1:7788/generated-content/...`；
    /// - 远程直连：按 `ws://` / `wss://` 还原对应 `http://` / `https://`；
    /// - iOS 内置 Tailscale：复用 `FrameConnection.tunnel` 在本机开的回环转发口，不装 VPN 也能在应用内直接预览。
    public func resolveGeneratedContentHTTPURL(for reference: ArtifactReference) -> URL? {
        Self.resolveGeneratedContentURL(
            endpoint: client.endpoint,
            reference: reference,
            tunnel: FrameConnection.tunnel
        )
    }

    /// 供「在外部浏览器中打开」使用的直连地址（不走进程内临时回环转发口）
    public func resolveGeneratedContentExternalURL(for reference: ArtifactReference) -> URL? {
        Self.resolveGeneratedContentURL(
            endpoint: client.endpoint,
            reference: reference,
            tunnel: nil
        )
    }

    /// 纯映射函数（便于单测覆盖本地 / 远程 / 内置 Tailscale 隧道三种路径）
    public static func resolveGeneratedContentURL(
        endpoint: EngineEndpoint,
        reference: ArtifactReference,
        tunnel: ((_ host: String, _ port: Int, _ secure: Bool) -> Int?)?
    ) -> URL? {
        let path = reference.httpPath
        switch endpoint {
        case .unix:
            return URL(string: "http://127.0.0.1:\(EngineProtocol.defaultPort)\(path)")
        case .webSocket(let host, let port):
            if let localPort = tunnel?(host, port, false) {
                return URL(string: "http://127.0.0.1:\(localPort)\(path)")
            }
            let hostPart = formattedHost(host)
            let portPart = port == 80 ? "" : ":\(port)"
            return URL(string: "http://\(hostPart)\(portPart)\(path)")
        case .secureWebSocket(let host, let port):
            if let localPort = tunnel?(host, port, true) {
                return URL(string: "http://127.0.0.1:\(localPort)\(path)")
            }
            let hostPart = formattedHost(host)
            let portPart = port == EngineEndpoint.secureDefaultPort ? "" : ":\(port)"
            return URL(string: "https://\(hostPart)\(portPart)\(path)")
        }
    }

    private static func formattedHost(_ host: String) -> String {
        host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    }
}
