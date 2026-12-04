import AppKit
import Foundation
import LuluBotCore
import LuluBotKit
import Security
import Synchronization

/// 远程 server 的连接设置：地址存 UserDefaults，令牌存钥匙串；没有地址即连本机 server
enum RemoteServerSettings {
    /// 远程 server 地址（ws://host:port）的 UserDefaults 键
    static let addressDefaultsKey = "remoteServerAddress"
    /// 钥匙串中保存令牌的服务名
    private static let keychainService = "com.maskzh.LuluBot.remote-token"

    static var address: String? {
        get { UserDefaults.standard.string(forKey: addressDefaultsKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: addressDefaultsKey) }
    }

    static var endpoint: EngineEndpoint? {
        address.flatMap { EngineEndpoint.webSocket(parsing: $0, defaultPort: EngineProtocol.defaultPort) }
    }

    static func token(for address: String) -> String? {
        var query = baseQuery(address)
        query[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func setToken(_ token: String?, for address: String) {
        SecItemDelete(baseQuery(address) as CFDictionary)
        guard let token else { return }
        var item = baseQuery(address)
        item[kSecValueData as String] = Data(token.utf8)
        SecItemAdd(item as CFDictionary, nil)
    }

    private static func baseQuery(_ address: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: address]
    }
}

/// 远程模式下 server 上的文件：按需下载到本机缓存后再预览、打开或在访达中显示；本机模式原样使用
@MainActor
@Observable
final class RemoteFiles {
    static let shared = RemoteFiles()

    /// 远程模式下用于下载文件的客户端（本机模式为 nil）
    @ObservationIgnored weak var client: EngineClient?
    /// 有文件下载完成时递增，视图据此重新加载
    private(set) var revision = 0
    @ObservationIgnored private var downloading: [String: Task<URL?, Never>] = [:]
    /// 是否远程模式（供后台线程上的存在性检查读取）
    private nonisolated static let remoteFlag = Mutex(false)

    var isRemote: Bool { client != nil }

    /// 缓存目录：按 server 上的完整路径镜像，保持文件名不变
    private var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/remote", isDirectory: true)
    }

    /// server 路径对应的本机文件；远程模式下必要时先下载
    func fetch(_ url: URL) async -> URL? {
        guard url.isFileURL else { return url }
        guard let client else { return url }
        let local = cacheRoot.appendingPathComponent(url.path)
        if FileManager.default.fileExists(atPath: local.path) { return local }
        if let running = downloading[url.path] { return await running.value }
        let task = Task<URL?, Never> { @MainActor in
            defer { downloading.removeValue(forKey: url.path) }
            guard let data = try? await client.readFile(path: url.path) else { return nil }
            try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? data.write(to: local, options: .atomic)) != nil else { return nil }
            revision += 1
            return local
        }
        downloading[url.path] = task
        return await task.value
    }

    /// 已下载到本机的文件（不触发下载）；本机模式原样返回
    func cached(_ path: String) -> String? {
        guard isRemote else { return path }
        let local = cacheRoot.appendingPathComponent(path).path
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    /// 文件是否存在：远程模式下无法廉价检查，视为存在
    nonisolated static func exists(_ path: String) -> Bool {
        remoteFlag.withLock { $0 } || FileManager.default.fileExists(atPath: path)
    }

    func open(_ url: URL) {
        guard url.isFileURL, isRemote else {
            NSWorkspace.shared.open(url)
            return
        }
        Task { if let local = await fetch(url) { NSWorkspace.shared.open(local) } }
    }

    func reveal(_ url: URL) {
        guard isRemote else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return
        }
        Task { if let local = await fetch(url) { NSWorkspace.shared.activateFileViewerSelecting([local]) } }
    }

    /// 切换连接目标时清掉旧缓存
    func reset(client: EngineClient?) {
        self.client = client
        Self.remoteFlag.withLock { $0 = client != nil }
        downloading.removeAll()
        try? FileManager.default.removeItem(at: cacheRoot)
        revision += 1
    }
}
