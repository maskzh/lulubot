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
    /// 远程模式下已确认 server 上不存在的文件路径（卡片据此隐藏，与 Mac 过滤本机已删文件一致）
    public private(set) var missingPaths: Set<String> = []
    @ObservationIgnored private var probedPaths: Set<String> = []
    /// 正在下载的文件进度（server 路径 → 0...1），卡片据此画圆形进度
    public private(set) var downloadProgress: [String: Double] = [:]
    /// 远程模式下已下载到本机缓存的 server 路径（卡片据此显示「已下载」角标）
    public private(set) var downloadedPaths: Set<String> = []
    /// 下载分块大小：比协议上限小，进度更细（旧 server 按请求的长度返回，兼容）
    private static let progressChunkSize = 512 << 10
    @ObservationIgnored private var downloading: [String: Task<URL?, Never>] = [:]
    /// 是否远程模式
    private nonisolated static let remoteFlag = Mutex(false)
    /// server 主目录（快照带来；本机模式与本机相同）
    private nonisolated static let serverHome = Mutex<String?>(nil)

    /// 展开回复里 ~ 开头路径用的主目录（远程时是 server 的，旧版 server 为 nil）
    public nonisolated static var serverHomeDirectory: String? {
        get { serverHome.withLock { $0 } }
        set { serverHome.withLock { $0 = newValue } }
    }

    public var isRemote: Bool { client != nil }

    /// 缓存目录：按 server 地址分开，目录内镜像 server 路径（头像、附件文件名都带时间或任务 id，同路径不会换内容）
    var cacheRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/remote", isDirectory: true)
        return client.map { base.appendingPathComponent($0.endpoint.cacheKey, isDirectory: true) } ?? base
    }

    /// 本机文件，必要时先下载
    public func fetch(_ url: URL) async -> URL? {
        guard url.isFileURL else { return url }
        guard let client else { return url }
        let local = cacheRoot.appendingPathComponent(url.path)
        if FileManager.default.fileExists(atPath: local.path) {
            downloadedPaths.insert(url.path)
            return local
        }
        if let running = downloading[url.path] { return await running.value }
        let task = Task<URL?, Never> { @MainActor in
            defer {
                downloading.removeValue(forKey: url.path)
                downloadProgress.removeValue(forKey: url.path)
            }
            downloadProgress[url.path] = 0
            guard let data = try? await client.readFile(path: url.path, chunkSize: Self.progressChunkSize, onProgress: { [weak self] progress in
                self?.downloadProgress[url.path] = progress
            }) else { return nil }
            try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? data.write(to: local, options: .atomic)) != nil else { return nil }
            downloadedPaths.insert(url.path)
            revision += 1
            return local
        }
        downloading[url.path] = task
        return await task.value
    }

    /// 远程时向 server 确认文件还在不在（每个路径只问一次；本机模式与已缓存的文件不用问）
    public func probe(_ path: String) async {
        guard let client, cached(path) == nil, probedPaths.insert(path).inserted else { return }
        switch await client.fileExists(path: path) {
        case false?: missingPaths.insert(path)
        case nil: probedPaths.remove(path)
        default: break
        }
    }

    /// 已下载的本机文件
    /// 文件卡片是否显示「已下载」角标（只读内存，渲染时可直接调用）
    public func isDownloaded(_ path: String) -> Bool { downloadedPaths.contains(path) }

    /// 查一次本机缓存，已下载就记下（卡片出现时在任务里调用，不在渲染路径读盘）
    public func checkDownloaded(_ path: String) {
        guard isRemote, !downloadedPaths.contains(path), cached(path) != nil else { return }
        downloadedPaths.insert(path)
    }

    /// 是否提供「移除下载」：远程模式、已下载且不在下载中（只读内存，渲染时可直接调用）
    public func canRemoveDownload(_ path: String) -> Bool {
        isRemote && downloadedPaths.contains(path) && downloadProgress[path] == nil
    }

    /// 移除下载：只删客户端缓存里的那份，不碰 server 上的原文件；之后再打开会重新下载
    public func removeDownload(_ path: String) {
        guard canRemoveDownload(path) else { return }
        try? FileManager.default.removeItem(at: cacheRoot.appendingPathComponent(path))
        downloadedPaths.remove(path)
        revision += 1
    }

    public func cached(_ path: String) -> String? {
        guard isRemote else { return path }
        let local = cacheRoot.appendingPathComponent(path).path
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    /// 文件是否存在（远程视为存在）
    public nonisolated static func exists(_ path: String) -> Bool {
        remoteFlag.withLock { $0 } || FileManager.default.fileExists(atPath: path)
    }

    /// 换连接：缓存按 server 地址分目录，不清空，冷启动和重连都直接用已下载的文件
    public func reset(client: EngineClient?) {
        self.client = client
        Self.remoteFlag.withLock { $0 = client != nil }
        downloading.removeAll()
        missingPaths.removeAll()
        probedPaths.removeAll()
        downloadedPaths.removeAll()
        revision += 1
    }
}
