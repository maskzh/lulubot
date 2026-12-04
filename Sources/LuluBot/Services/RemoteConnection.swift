import AppKit
import Foundation
import LuluBotCore
import LuluBotKit
import Synchronization

/// 远程 server 地址设置，为空连本机
enum RemoteServerSettings {
    /// 远程地址的 UserDefaults 键
    static let addressDefaultsKey = "remoteServerAddress"

    static var address: String? {
        get { UserDefaults.standard.string(forKey: addressDefaultsKey).flatMap { $0.isEmpty ? nil : $0 } }
        set { UserDefaults.standard.set(newValue, forKey: addressDefaultsKey) }
    }

    static var endpoint: EngineEndpoint? {
        address.flatMap { EngineEndpoint.webSocket(parsing: $0, defaultPort: EngineProtocol.defaultPort) }
    }
}

/// 远程模式下按需下载 server 上的文件
@MainActor
@Observable
final class RemoteFiles {
    static let shared = RemoteFiles()

    /// 下载用的客户端（本机为 nil）
    @ObservationIgnored weak var client: EngineClient?
    /// 下载完成时递增
    private(set) var revision = 0
    @ObservationIgnored private var downloading: [String: Task<URL?, Never>] = [:]
    /// 是否远程模式
    private nonisolated static let remoteFlag = Mutex(false)

    var isRemote: Bool { client != nil }

    /// 缓存目录，镜像 server 路径
    private var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/remote", isDirectory: true)
    }

    /// 本机文件，必要时先下载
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

    /// 已下载的本机文件
    func cached(_ path: String) -> String? {
        guard isRemote else { return path }
        let local = cacheRoot.appendingPathComponent(path).path
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    /// 文件是否存在（远程视为存在）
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
