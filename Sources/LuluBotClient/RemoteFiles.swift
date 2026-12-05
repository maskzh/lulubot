import Foundation
import LuluBotKit
import Observation
import Synchronization

/// 远程模式下按需下载 server 上的文件（Mac 与 iOS 共用；打开 / 在访达中显示等平台动作由各端扩展）
@MainActor
@Observable
public final class RemoteFiles {
    public static let shared = RemoteFiles()

    /// 下载用的客户端（本机为 nil）
    @ObservationIgnored public private(set) weak var client: EngineClient?
    /// 下载完成时递增
    public private(set) var revision = 0
    @ObservationIgnored private var downloading: [String: Task<URL?, Never>] = [:]
    /// 是否远程模式
    private nonisolated static let remoteFlag = Mutex(false)

    public var isRemote: Bool { client != nil }

    /// 缓存目录，镜像 server 路径
    private var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/remote", isDirectory: true)
    }

    /// 本机文件，必要时先下载
    public func fetch(_ url: URL) async -> URL? {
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
    public func cached(_ path: String) -> String? {
        guard isRemote else { return path }
        let local = cacheRoot.appendingPathComponent(path).path
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    /// 文件是否存在（远程视为存在）
    public nonisolated static func exists(_ path: String) -> Bool {
        remoteFlag.withLock { $0 } || FileManager.default.fileExists(atPath: path)
    }

    /// 切换连接目标时清掉旧缓存
    public func reset(client: EngineClient?) {
        self.client = client
        Self.remoteFlag.withLock { $0 = client != nil }
        downloading.removeAll()
        try? FileManager.default.removeItem(at: cacheRoot)
        revision += 1
    }
}
