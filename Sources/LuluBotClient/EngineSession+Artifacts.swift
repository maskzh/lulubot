import Foundation
import LuluBotCore
import LuluBotKit

extension EngineSession {
    /// 将网页 / 制品引用解析为可供内置 `WKWebView`、图片与视频加载的 HTTP/HTTPS 地址：
    /// - 本机 Mac：走 `http://127.0.0.1:7788/artifacts/...`；
    /// - 远程直连：按 `ws://` / `wss://` 还原对应 `http://` / `https://`；
    /// - iOS 内置 Tailscale：复用 `FrameConnection.tunnel` 在本机开的回环转发口，不装 VPN 也能在应用内直接预览。
    public func resolveArtifactHTTPURL(for reference: ArtifactReference) -> URL? {
        Self.resolveArtifactURL(
            endpoint: client.endpoint,
            reference: reference,
            tunnel: FrameConnection.tunnel
        )
    }

    /// 供「在外部浏览器中打开」使用的直连地址（不走进程内临时回环转发口）
    public func resolveArtifactExternalURL(for reference: ArtifactReference) -> URL? {
        Self.resolveArtifactURL(
            endpoint: client.endpoint,
            reference: reference,
            tunnel: nil
        )
    }

    /// 解析指定网页制品版本的封面 HTTP 地址（`/artifacts/<id>/.covers/v<N>.jpg`）
    public func resolveArtifactCoverHTTPURL(for meta: ArtifactMeta, version: Int? = nil) -> URL? {
        resolveArtifactHTTPURL(for: meta.coverReference(version: version))
    }

    /// 解析指定网页制品版本的封面 HTTP 地址（按 ID 与版本）
    public func resolveArtifactCoverHTTPURL(id: String, version: Int) -> URL? {
        resolveArtifactHTTPURL(for: ArtifactReference(id: id, assetPath: ArtifactReference.coverAssetPath(version: version)))
    }

    /// 静默回传本地生成的网页封面：同一 `(id, version)` 本连接只发一次，失败吞错不弹 toast（兼容旧版服务端）
    public func uploadArtifactCoverIfNeeded(id: String, version: Int, data: Data) {
        guard version > 0, !data.isEmpty else { return }
        let key = "\(id)#\(version)"
        guard artifactCoverUploadKeys.insert(key).inserted else { return }
        Task { [weak self] in
            _ = try? await self?.request(.saveArtifactCover(id: id, version: version, data: data))
        }
    }

    /// 纯映射函数（便于单测覆盖本地 / 远程 / 内置 Tailscale 隧道三种路径）
    public static func resolveArtifactURL(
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
