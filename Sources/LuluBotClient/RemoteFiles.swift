import Foundation
import LuluBotCore
import LuluBotKit
import Observation
import Synchronization

/// 远程模式下按需下载 server 上的文件（Mac 与 iOS 共用；打开 / 在访达中显示等平台动作由各端扩展）
@MainActor
@Observable
public final class RemoteFiles {
    /// 当前由用户主动触发、正在等待下载打开的远程文件（供 Mac 与 iOS 顶部统一展示加载胶囊）
    public struct ActiveDownload: Equatable, Sendable {
        public let id: UUID
        /// server 上的文件路径
        public let path: String
        /// 展示给用户的文件名
        public let displayName: String
        /// 下载进度（0...1；尚未收到首块总大小时为 nil）
        public var progress: Double?

        public init(id: UUID = UUID(), path: String, displayName: String, progress: Double? = nil) {
            self.id = id
            self.path = path
            self.displayName = displayName
            self.progress = progress
        }
    }

    /// 面向预览/打开的文件获取结果（区分取消与失败，避免用户主动取消时误弹缺失提示）
    public enum PresentationFetchResult: Equatable, Sendable {
        case ready(URL)
        case cancelled
        case failed
    }

    private struct PendingUpload {
        let conversationId: String
        let key: String
        let stagedURL: URL
        let createdAt: Date
    }

    private struct ActivePresentation {
        let id: UUID
        let path: String
        let task: Task<PresentationFetchResult, Never>
    }

    typealias FileDataFetcher = @MainActor (_ path: String, _ onProgress: @escaping @MainActor (Double) -> Void) async -> Data?

    /// 下载用的客户端（本机为 nil）
    @ObservationIgnored public private(set) weak var client: EngineClient?
    /// 下载完成或缓存写入时递增
    public private(set) var revision = 0
    /// 远程模式下已确认 server 上不存在的文件路径（卡片据此隐藏，与 Mac 过滤本机已删文件一致）
    public private(set) var missingPaths: Set<String> = []
    @ObservationIgnored private var probedPaths: Set<String> = []
    /// 正在下载的文件进度（server 路径 → 0...1），卡片据此画圆形进度
    public private(set) var downloadProgress: [String: Double] = [:]
    /// 远程模式下已下载到本机缓存的 server 路径（卡片据此显示「已下载」角标）
    public private(set) var downloadedPaths: Set<String> = []
    /// 远程文件大小缓存（server 路径 → 字节数，供文件卡片展示文件大小；下载完成或零字节探测时写入）
    public private(set) var fileSizes: [String: Int64] = [:]
    /// 当前用户主动打开且正在下载的远程文件（用于两端统一的顶部加载交互）
    public private(set) var activeDownload: ActiveDownload?
    /// 下载分块大小：比协议上限小，进度更细（旧 server 按请求的长度返回，兼容）
    private static let progressChunkSize = 512 << 10
    /// 显示顶部加载胶囊前的宽限时间：极快下完的小文件不闪烁加载条
    private static let defaultRevealDelay: Duration = .milliseconds(150)
    /// 待认领上传暂存的过期时长（秒）
    private static let pendingUploadTTL: TimeInterval = 60
    /// 本机上传缓存暂存子目录名
    private static let pendingUploadsDirName = ".pending-uploads"
    /// 截图附件的固定键（与 `BotStore.archiveAttachments` 对齐）
    public static let screenshotAttachmentKey = "screenshot"

    @ObservationIgnored private var downloading: [String: Task<URL?, Never>] = [:]
    /// 正在探测大小的服务器路径集合（避免同一路径并发重复请求）
    @ObservationIgnored private var sizeProbingPaths: Set<String> = []
    @ObservationIgnored private var pendingUploads: [PendingUpload] = []
    @ObservationIgnored private var activePresentation: ActivePresentation?
    @ObservationIgnored private let cacheRootOverride: URL?
    @ObservationIgnored private let customFetcher: FileDataFetcher?
    @ObservationIgnored private let revealDelay: Duration
    @ObservationIgnored private let forceRemote: Bool
    /// 当前实例是否处于远程模式
    private nonisolated let instanceRemoteFlag: Mutex<Bool>
    /// 当前实例的 server 主目录（展开 ~ 路径与写缓存时使用，多服互不覆盖）
    private nonisolated let homeDirectoryLock = Mutex<String?>(nil)

    public convenience init() {
        self.init(
            cacheRootOverride: nil,
            forceRemote: false,
            revealDelay: RemoteFiles.defaultRevealDelay,
            fetcher: nil
        )
    }

    init(
        cacheRootOverride: URL? = nil,
        forceRemote: Bool = false,
        revealDelay: Duration = RemoteFiles.defaultRevealDelay,
        fetcher: FileDataFetcher? = nil
    ) {
        self.cacheRootOverride = cacheRootOverride
        self.forceRemote = forceRemote
        self.revealDelay = revealDelay
        self.customFetcher = fetcher
        self.instanceRemoteFlag = Mutex(forceRemote)
    }

    /// 当前连接展开回复里 ~ 开头路径用的主目录（实例隔离，不跨服覆盖）
    public nonisolated var homeDirectory: String? {
        get { homeDirectoryLock.withLock { $0 } }
        set { homeDirectoryLock.withLock { $0 = newValue } }
    }

    public var isRemote: Bool { forceRemote || client != nil }

    /// 远程文件缓存的公共根目录（各服务器地址再分子目录）
    private static var cacheBaseDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LuluBot/remote", isDirectory: true)
    }

    /// 按服务器端点清理对应的远程文件缓存目录（移除服务器时调用）
    public static func clearCache(for endpoint: EngineEndpoint) {
        let dir = cacheBaseDirectory.appendingPathComponent(endpoint.cacheKey, isDirectory: true)
        try? FileManager.default.removeItem(at: dir)
    }

    /// 缓存目录：按 server 地址分开，目录内镜像 server 路径（头像、附件文件名都带时间或任务 id，同路径不会换内容）
    var cacheRoot: URL {
        if let cacheRootOverride { return cacheRootOverride }
        return client.map { Self.cacheBaseDirectory.appendingPathComponent($0.endpoint.cacheKey, isDirectory: true) } ?? Self.cacheBaseDirectory
    }

    private var pendingUploadsRoot: URL {
        cacheRoot.appendingPathComponent(Self.pendingUploadsDirName, isDirectory: true)
    }

    /// 本机文件，必要时先下载（供后台预取、缩略图与内部复用；不触发顶部加载交互）
    public func fetch(_ url: URL) async -> URL? {
        guard url.isFileURL else { return url }
        guard isRemote else { return url }
        let local = cacheRoot.appendingPathComponent(url.path)
        if FileManager.default.fileExists(atPath: local.path) {
            downloadedPaths.insert(url.path)
            return local
        }
        if let running = downloading[url.path] { return await running.value }
        let remotePath = url.path
        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            defer {
                self.downloading.removeValue(forKey: remotePath)
                self.downloadProgress.removeValue(forKey: remotePath)
            }
            self.downloadProgress[remotePath] = 0
            let onProgress: @MainActor (Double) -> Void = { [weak self] progress in
                guard let self else { return }
                self.downloadProgress[remotePath] = progress
                if var active = self.activeDownload, active.path == remotePath {
                    active.progress = progress
                    self.activeDownload = active
                }
            }
            let data: Data?
            if let customFetcher = self.customFetcher {
                data = await customFetcher(remotePath, onProgress)
            } else if let client = self.client {
                data = try? await client.readFile(path: remotePath, chunkSize: Self.progressChunkSize, onProgress: onProgress)
            } else {
                data = nil
            }
            guard !Task.isCancelled, let data else { return nil }
            try? FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? data.write(to: local, options: .atomic)) != nil else { return nil }
            self.downloadedPaths.insert(remotePath)
            self.fileSizes[remotePath] = Int64(data.count)
            self.missingPaths.remove(remotePath)
            self.revision += 1
            return local
        }
        downloading[remotePath] = task
        return await task.value
    }

    /// 面向用户点击打开/预览的文件获取：已缓存立即返回；需远程下载时驱动统一的顶部加载交互（超过宽限时长再显现，支持取消与切文件）
    public func fetchForPresentation(_ url: URL, displayName: String? = nil) async -> PresentationFetchResult {
        guard url.isFileURL, isRemote else { return .ready(url) }
        if let cachedPath = cached(url.path) {
            downloadedPaths.insert(url.path)
            return .ready(URL(fileURLWithPath: cachedPath))
        }

        // 连点新文件时取消前一次等待中的展示下载，防止乱序弹出
        if let previous = activePresentation {
            previous.task.cancel()
            activePresentation = nil
        }

        let downloadId = UUID()
        let remotePath = url.path
        let name = displayName ?? (url.lastPathComponent.isEmpty ? remotePath : url.lastPathComponent)
        let delay = revealDelay

        let task = Task<PresentationFetchResult, Never> { @MainActor [weak self] in
            guard let self else { return .cancelled }
            let revealTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self, self.activePresentation?.id == downloadId else { return }
                self.activeDownload = ActiveDownload(
                    id: downloadId,
                    path: remotePath,
                    displayName: name,
                    progress: self.downloadProgress[remotePath]
                )
            }
            defer {
                revealTask.cancel()
                if self.activeDownload?.id == downloadId {
                    self.activeDownload = nil
                }
                if self.activePresentation?.id == downloadId {
                    self.activePresentation = nil
                }
            }

            let local = await self.fetch(url)
            if Task.isCancelled { return .cancelled }
            guard let local, FileManager.default.fileExists(atPath: local.path) else { return .failed }
            return .ready(local)
        }

        activePresentation = ActivePresentation(id: downloadId, path: remotePath, task: task)
        return await task.value
    }

    /// 取消当前由用户触发的远程文件下载（同时收起顶部加载胶囊）
    public func cancelActiveDownload() {
        guard let current = activePresentation else {
            activeDownload = nil
            return
        }
        activePresentation = nil
        activeDownload = nil
        current.task.cancel()
        downloading[current.path]?.cancel()
    }

    // MARK: - 上传后复用本机缓存

    /// 发送前/上传成功后暂存本机文件副本：待 server 落盘 inbox 并推送持久路径后立即写入缓存，避免刚发完又重新下载
    public func stagePendingUploads(_ entries: [(key: String, localURL: URL)], conversationId: String) {
        guard isRemote, !entries.isEmpty else { return }
        pruneExpiredPendingUploads()
        let fm = FileManager.default
        try? fm.createDirectory(at: pendingUploadsRoot, withIntermediateDirectories: true)
        let now = Date()
        for entry in entries where fm.fileExists(atPath: entry.localURL.path) {
            let stagedURL = pendingUploadsRoot.appendingPathComponent(UUID().uuidString)
            do {
                try fm.copyItem(at: entry.localURL, to: stagedURL)
                pendingUploads.append(PendingUpload(
                    conversationId: conversationId,
                    key: entry.key,
                    stagedURL: stagedURL,
                    createdAt: now
                ))
            } catch {
                continue
            }
        }
    }

    /// 发送失败时清理该会话的未认领上传暂存
    public func discardPendingUploads(for conversationId: String) {
        guard !pendingUploads.isEmpty else { return }
        let fm = FileManager.default
        pendingUploads.removeAll { item in
            guard item.conversationId == conversationId else { return false }
            try? fm.removeItem(at: item.stagedURL)
            return true
        }
    }

    /// 收到 server 推送的任务变更时，将待认领的本机上传文件写入对应 inbox 路径缓存
    public func claimPendingUploads(in tasks: [DispatchTask]) {
        guard isRemote, !pendingUploads.isEmpty, !tasks.isEmpty else { return }
        pruneExpiredPendingUploads()
        guard !pendingUploads.isEmpty else { return }

        // 按会话收集「attachmentKey -> server 持久路径」（越靠后越新，覆盖同 key 旧值）
        var resolvedPathsByConversation: [String: [String: String]] = [:]
        for task in tasks {
            let conversationId = task.conversationId
            collectPersistedPaths(attachments: task.attachments, segments: task.segments, into: &resolvedPathsByConversation[conversationId, default: [:]])
            for followUp in task.followUps {
                collectPersistedPaths(attachments: followUp.attachments, segments: followUp.segments, into: &resolvedPathsByConversation[conversationId, default: [:]])
            }
        }

        var remaining: [PendingUpload] = []
        for item in pendingUploads {
            if let remotePath = resolvedPathsByConversation[item.conversationId]?[item.key] {
                seedCache(remotePath: remotePath, fromStagedURL: item.stagedURL)
            } else {
                remaining.append(item)
            }
        }
        pendingUploads = remaining
    }

    private func collectPersistedPaths(
        attachments: MessageAttachments?,
        segments: [MessageSegment]?,
        into mapping: inout [String: String]
    ) {
        if let screenshotPath = attachments?.screenshotPath, screenshotPath.hasPrefix("/") {
            mapping[Self.screenshotAttachmentKey] = screenshotPath
        }
        if let items = attachments?.items {
            for item in items where item.kind != .url && item.pathOrURL.hasPrefix("/") {
                mapping[item.id] = item.pathOrURL
            }
        }
        if let segments {
            for case .token(let token) in segments {
                guard let key = token.attachmentKey,
                      let url = token.openURL,
                      url.isFileURL,
                      url.path.hasPrefix("/") else { continue }
                mapping[key] = url.path
            }
        }
    }

    private func seedCache(remotePath: String, fromStagedURL stagedURL: URL) {
        let fm = FileManager.default
        let local = cacheRoot.appendingPathComponent(remotePath)
        if fm.fileExists(atPath: local.path) {
            try? fm.removeItem(at: stagedURL)
            downloadedPaths.insert(remotePath)
            missingPaths.remove(remotePath)
            return
        }
        do {
            try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: stagedURL, to: local)
            downloadedPaths.insert(remotePath)
            missingPaths.remove(remotePath)
            revision += 1
        } catch {
            try? fm.removeItem(at: stagedURL)
        }
    }

    private func pruneExpiredPendingUploads() {
        let cutoff = Date().addingTimeInterval(-Self.pendingUploadTTL)
        let fm = FileManager.default
        pendingUploads.removeAll { item in
            guard item.createdAt < cutoff else { return false }
            try? fm.removeItem(at: item.stagedURL)
            return true
        }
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

    /// 读取已缓存的远程文件大小（只读内存，渲染时可直接调用；未知返回 nil）
    public func cachedFileSize(for path: String) -> Int64? {
        fileSizes[path]
    }

    /// 探测远程文件大小：只向 server 读 0 字节取 totalSize，不下载文件内容；已有缓存或本机模式直接跳过
    public func probeSize(_ path: String) async {
        guard isRemote, fileSizes[path] == nil, sizeProbingPaths.insert(path).inserted else { return }
        defer { sizeProbingPaths.remove(path) }
        if let local = cached(path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: local),
           let size = attrs[.size] as? NSNumber {
            fileSizes[path] = size.int64Value
            return
        }
        guard let client, let size = await client.fileSize(path: path) else { return }
        fileSizes[path] = size
    }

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

    /// 远程路径在本机缓存中的位置（纯路径换算、不读盘，渲染路径可直接调用；本机模式即原路径）
    public func cacheLocation(for path: String) -> String {
        isRemote ? cacheRoot.appendingPathComponent(path).path : path
    }

    public func cached(_ path: String) -> String? {
        let local = cacheLocation(for: path)
        guard isRemote else { return local }
        return FileManager.default.fileExists(atPath: local) ? local : nil
    }

    /// 实例级文件存在性检查（远程连接视为存在，多服互不污染）
    public nonisolated func fileExists(_ path: String) -> Bool {
        instanceRemoteFlag.withLock { $0 } || FileManager.default.fileExists(atPath: path)
    }

    /// 换连接：缓存按 server 地址分目录，不清空，冷启动和重连都直接用已下载的文件
    public func reset(client: EngineClient?) {
        cancelActiveDownload()
        let fm = FileManager.default
        for item in pendingUploads { try? fm.removeItem(at: item.stagedURL) }
        pendingUploads.removeAll()
        self.client = client
        let remote = forceRemote || client != nil
        instanceRemoteFlag.withLock { $0 = remote }
        downloading.removeAll()
        missingPaths.removeAll()
        probedPaths.removeAll()
        downloadedPaths.removeAll()
        fileSizes.removeAll()
        sizeProbingPaths.removeAll()
        revision += 1
    }
}
