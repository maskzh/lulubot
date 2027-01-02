import Foundation
import LuluBotCore
import os

/// lulubot-server 的客户端：连接、握手、发请求，断线自动重连。
/// 连接 lulubot-server 的客户端；只有本机 App 客户端负责拉起 / 替换 server
@MainActor
public final class EngineClient {
    public enum ClientError: LocalizedError {
        case disconnected
        case failure(String)

        public var errorDescription: String? {
            switch self {
            case .disconnected: return L("与 \(L10n.appName) 后台服务的连接已断开", "Lost connection to the \(L10n.appName) server")
            case .failure(let message): return message
            }
        }
    }

    /// 首次重连等待（秒）
    private static let initialRetryDelay: Double = 0.2
    /// 重连等待上限（秒）
    private static let maxRetryDelay: Double = 2
    /// 远程 server 连续多少次在握手应答前断开，就判定它读不懂握手（版本过旧）而停止重连
    private static let maxHandshakeDrops = 3
    /// 本机握手超时（用于探测旧 Protocol v8 Swift server 不回复也不关闭的情况）
    private static let defaultLocalHandshakeTimeout: Duration = .seconds(2)
    /// 旧版 server 收到兼容停机帧后的断开宽限时长
    private static let legacyReplaceCloseGrace: Duration = .milliseconds(500)
    /// 本机连不上多少次后重置 hasLaunchedServer，允许重新尝试拉起
    private static let maxLocalLaunchRetryConnects = 4
    /// 远程读写文件的分块大小
    public static let fileChunkSize = 4 << 20
    /// 兼容旧 Protocol v8 Swift server 的停机控制帧（用于 v8 → v9 平滑替换）
    private static let legacyV8StopServerFrame = Data(#"{"id":0,"request":{"stopServer":{}}}"#.utf8)

    public let endpoint: EngineEndpoint
    private let serverURL: URL?
    private let kind: ClientKind

    /// 无法补发时的全量状态
    public var onSnapshot: ((EngineSnapshot) -> Void)?
    public var onEvent: ((EngineEvent) -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 App）
    public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?
    /// 握手被拒，不再重连
    public var onRejected: ((String) -> Void)?
    /// 连接状态变化
    public var onConnectionChange: ((Bool) -> Void)?

    /// 当前连接（测试可直接替换以验证代次守卫）
    var connection: FrameConnection?
    /// 连接代次，丢弃过期结果
    var generation = 0
    public private(set) var isReady = false
    private var nextId = 0
    private var pending: [Int: CheckedContinuation<EngineReply, Error>] = [:]
    /// 握手阶段正在等待的快照请求 id：收到应答时同步写入镜像与游标，避免同批次紧跟的事件帧先执行后被快照覆盖
    private var pendingHandshakeSnapshotId: Int?
    /// 握手完成前发起的请求
    private var outbox: [ClientFrame] = []
    private var retryDelay = initialRetryDelay
    /// 已收到的事件位置
    private var cursor: EventCursor?
    /// 本次运行已拉起过 server（连不上时只拉起一次，之后只重试连接）
    private var hasLaunchedServer = false
    /// 本次运行已替换过旧版本 server（避免构建标识对不上时反复替换）
    private var hasReplacedServer = false
    /// 本机拉起 server 后连续连接失败的次数（达到上限后重新允许拉起）
    private var failedLocalConnects = 0
    /// 本实例使用的本机握手超时（测试可缩短）
    var localHandshakeTimeout: Duration = defaultLocalHandshakeTimeout
    private var isStopped = false
    /// 已发出握手、还没收到应答
    private var awaitingHello = false
    /// 远程 server 连续在握手应答前断开的次数
    private var handshakeDrops = 0
    /// 本轮开始连接的时间，握手完成时记录耗时
    private var connectStartedAt: ContinuousClock.Instant?
    /// 握手耗时写系统日志，排查连接慢用（`log show --predicate 'category == "client"'`）
    private let logger = Logger(subsystem: "com.maskzh.LuluBot", category: "client")
    /// 进后台时主动断开了（不对外报断开，回前台 reconnect 后按宽限期处理）
    private var isPaused = false
    /// 正在拨号（建连与升级尚未出结果）的代次，宽限期届满时据此判断是否仍在连接中
    private var dialingGeneration: Int?
    /// 主动重连的宽限期截止时间：之前连不上不报断开（网络、tailnet 刚恢复），过了仍连不上才报
    private var quietReconnectDeadline: ContinuousClock.Instant?
    /// 主动重连后不报断开的宽限期（覆盖后台唤醒与网络刚恢复时的前几次重连）
    public static let quietReconnectGrace: Duration = .seconds(5)
    /// 本实例使用的宽限期（测试里缩短）
    var reconnectGrace: Duration = quietReconnectGrace
    /// 等待首次握手完成的调用方
    private var readyWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiterId = 0

    public init(
        endpoint: EngineEndpoint = .unix(path: EngineProtocol.socketURL().path),
        serverURL: URL? = EngineProtocol.bundledServerURL(),
        kind: ClientKind = .app
    ) {
        self.endpoint = endpoint
        // 远程 server 不由本机管理
        self.serverURL = endpoint.isRemote ? nil : serverURL
        self.kind = kind
    }

    public convenience init(socketURL: URL, serverURL: URL?, kind: ClientKind = .app) {
        self.init(endpoint: .unix(path: socketURL.path), serverURL: serverURL, kind: kind)
    }

    /// 等到握手完成；超时或被拒绝时返回 false
    public func waitUntilReady(timeout: Duration) async -> Bool {
        if isReady { return true }
        if isStopped { return false }
        nextWaiterId += 1
        let waiterId = nextWaiterId
        return await withCheckedContinuation { continuation in
            readyWaiters[waiterId] = continuation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.readyWaiters.removeValue(forKey: waiterId)?.resume(returning: false)
            }
        }
    }

    /// 当前事件位置（与镜像数据同步推进，存本地缓存用）
    public var eventCursor: EventCursor? { cursor }

    /// 从本地缓存的事件位置补发（连接前调用；补不上时 server 照常发快照）
    public func resume(from cursor: EventCursor) {
        self.cursor = cursor
    }

    public func start() {
        isStopped = false
        connect()
    }

    /// 立即重连（回到前台、tailnet 刚上线）：丢掉当前连接马上重连，按事件位置补发、不重拉快照；
    /// 宽限期内不报断开，宽限期届满仍连不上 server 则明确上报断开（避免卡在连接中或陈旧的已连接态）
    public func reconnect() {
        guard !isStopped else { return }
        let grace = reconnectGrace
        quietReconnectDeadline = .now + grace
        isPaused = false
        dropConnectionQuietly()
        retryDelay = Self.initialRetryDelay
        connect()
        let expectedDeadline = quietReconnectDeadline
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: grace)
            guard let self, !self.isStopped, !self.isReady, self.quietReconnectDeadline == expectedDeadline else { return }
            // 正在拨号，或连接已建立、握手与补发还在进行（tailnet 上较慢）：仍是连接中，不报断开；之后失败由 connectionLost 按已过期的截止时间上报
            guard self.connection == nil, self.dialingGeneration == nil else { return }
            self.quietReconnectDeadline = nil
            self.onConnectionChange?(false)
        }
    }

    /// 进后台时调用：安静地断开，不对外报断开、不自动重连（挂起期间连接本来也会失效），回前台调 reconnect 按事件位置补发
    public func pause() {
        guard !isStopped else { return }
        isPaused = true
        // 丢弃进行中的连接尝试与排队的重连
        dropConnectionQuietly()
    }

    /// 断开当前连接，不走断线流程（不报断开、不排重连），并推进代次作废旧连接回调
    private func dropConnectionQuietly() {
        generation += 1
        if let stale = connection {
            connection = nil
            stale.close()
        }
        isReady = false
        awaitingHello = false
        pendingHandshakeSnapshotId = nil
        failSentRequests()
    }

    /// 断开且不再重连
    public func stop() {
        isStopped = true
        generation += 1
        if let stale = connection {
            connection = nil
            stale.close()
        }
        isReady = false
        awaitingHello = false
        pendingHandshakeSnapshotId = nil
        failSentRequests()
        outbox.removeAll()
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: false) }
    }

    /// 发请求并等待应答；server 返回失败时抛出
    @discardableResult
    public func request(_ request: EngineRequest) async throws -> EngineReply {
        guard !isStopped else { throw ClientError.disconnected }
        nextId += 1
        let frame = ClientFrame(id: nextId, request: request)
        let reply = try await withCheckedThrowingContinuation { continuation in
            pending[frame.id] = continuation
            if isReady {
                connection?.send(frame)
            } else {
                outbox.append(frame)
            }
        }
        if case .failure(let message) = reply { throw ClientError.failure(message) }
        return reply
    }

    /// 请 server 彻底退出（菜单栏「退出」）并等它应答，之后不再重连
    public func shutdownServer() async {
        let connected = isReady && !isStopped
        if connected {
            let watchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(5))
                self?.stop()
            }
            _ = try? await request(.shutdown)
            watchdog.cancel()
        }
        stop()
    }

    // MARK: - 远程文件

    /// 读取 server 上的文件；`chunkSize` 越小进度越细（server 每块不超过 `fileChunkSize`），每读完一块回报 0...1 的进度
    public func readFile(path: String, chunkSize: Int = fileChunkSize, onProgress: ((Double) -> Void)? = nil) async throws -> Data {
        var data = Data()
        while true {
            guard case .fileChunk(let chunk, let totalSize) = try await request(.readFile(path: path, offset: data.count, length: chunkSize)) else {
                throw ClientError.failure(L("服务端响应异常", "Unexpected server response"))
            }
            data.append(chunk)
            let isDone = chunk.isEmpty || data.count >= totalSize
            onProgress?(isDone || totalSize == 0 ? 1 : Double(data.count) / Double(totalSize))
            if isDone { return data }
        }
    }

    /// server 上的文件是否还在：读 0 字节，server 报错视为不在；连接问题返回 nil（未知）
    public func fileExists(path: String) async -> Bool? {
        do {
            _ = try await request(.readFile(path: path, offset: 0, length: 0))
            return true
        } catch ClientError.failure {
            return false
        } catch {
            return nil
        }
    }

    /// 只读 0 字节取 server 上文件的总字节数（不传输文件内容）；不存在、目录或连接失败返回 nil
    public func fileSize(path: String) async -> Int64? {
        do {
            guard case .fileChunk(_, let totalSize) = try await request(.readFile(path: path, offset: 0, length: 0)) else {
                return nil
            }
            return Int64(totalSize)
        } catch {
            return nil
        }
    }

    /// 上传文件，返回 server 上的路径
    public func upload(fileURL: URL) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let uploadId = UUID().uuidString
        var offset = 0
        repeat {
            let end = min(offset + Self.fileChunkSize, data.count)
            let isLast = end == data.count
            let reply = try await request(.uploadFile(uploadId: uploadId, name: fileURL.lastPathComponent, offset: offset, data: data.subdata(in: offset..<end), isLast: isLast))
            if isLast {
                guard case .text(let path) = reply else { throw ClientError.failure(L("服务端响应异常", "Unexpected server response")) }
                return path
            }
            offset = end
        } while true
    }

    // MARK: - 连接与握手

    private func connect() {
        guard !isStopped else { return }
        generation += 1
        let current = generation
        if connectStartedAt == nil { connectStartedAt = .now }
        let endpoint = endpoint
        dialingGeneration = current
        Task { @MainActor [weak self] in
            let result: Result<FrameConnection, Error>
            do { result = .success(try await FrameConnection.connect(to: endpoint)) } catch { result = .failure(error) }
            if self?.dialingGeneration == current { self?.dialingGeneration = nil }
            guard let self, current == self.generation, !self.isStopped else {
                if case .success(let connection) = result { connection.close() }
                return
            }
            switch result {
            case .success(let connection):
                self.connection = connection
                let attempt = current
                connection.start(
                    onFrame: { [weak self, weak connection] inbound in
                        guard let self, let connection else { return }
                        self.receive(inbound, from: connection, generation: attempt)
                    },
                    onClose: { [weak self, weak connection] in
                        guard let self, let connection else { return }
                        self.connectionClosed(from: connection, generation: attempt)
                    }
                )
                self.handshake()
            case .failure:
                self.connectionLost()
            }
        }
    }

    /// 握手与控制帧固定用 id 0，普通请求从 1 开始
    private func handshake() {
        awaitingHello = true
        connection?.send(ClientFrame(id: 0, request: .hello(protocolVersion: EngineProtocol.version, build: expectedBuild, client: kind)))
        // 本机升级场景：若旧 Protocol v8 Swift server 仍在运行，它无法解码 v9 hello 且不会关闭本机 socket；
        // 超时后补发 v8 停机帧并断开，触发拉起新版本 Go server。
        if serverURL != nil, !hasReplacedServer {
            let current = generation
            let timeout = localHandshakeTimeout
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, self.generation == current, self.awaitingHello, !self.isStopped, !self.hasReplacedServer else { return }
                self.replaceLegacyV8Server(generation: current)
            }
        }
    }

    /// 向无法解析 Protocol v9 的旧版 Swift server 发送 v8 停机帧并限时关闭连接
    private func replaceLegacyV8Server(generation current: Int) {
        awaitingHello = false
        hasReplacedServer = true
        hasLaunchedServer = false
        failedLocalConnects = 0
        connection?.send(encoded: Self.legacyV8StopServerFrame)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.legacyReplaceCloseGrace)
            guard let self, self.generation == current, !self.isStopped else { return }
            self.connection?.close()
        }
    }

    private var expectedBuild: String {
        serverURL.map(EngineProtocol.buildId(of:)) ?? "unknown"
    }

    /// 接收已解码入站帧：仅当前连接、当前代次且未停止时有效
    func receive(_ inbound: InboundServerFrame, from connection: FrameConnection, generation current: Int) {
        guard self.connection === connection, generation == current, !isStopped else { return }
        handle(inbound)
    }

    /// 当前连接断开回调：旧连接或旧代次的关闭事件直接丢弃
    func connectionClosed(from connection: FrameConnection, generation current: Int) {
        guard self.connection === connection, generation == current, !isStopped else { return }
        connectionLost()
    }

    func handle(_ inbound: InboundServerFrame) {
        switch inbound {
        case .frame(let frame):
            handle(frame)
        case .unknownEvent(_, let seq):
            // 未知事件静默忽略，但若携带有效 seq 仍推进游标
            if let seq, let current = cursor {
                cursor = EventCursor(epoch: current.epoch, seq: seq)
            }
        }
    }

    func handle(_ frame: ServerFrame) {
        switch frame {
        case .event(let event, let seq):
            if let current = cursor { cursor = EventCursor(epoch: current.epoch, seq: seq) }
            onEvent?(event)
        case .invoke(let request):
            Task { @MainActor in
                let response = await onInvoke?(request)
                    ?? SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
                _ = try? await self.request(.macResult(response))
            }
        case .reply(0, .hello(_, let build)):
            awaitingHello = false
            handshakeDrops = 0
            if build != expectedBuild, serverURL != nil, !hasReplacedServer {
                replaceServer()
                return
            }
            let current = generation
            let expected = connection
            Task { await self.finishHandshake(generation: current, connection: expected) }
        case .reply(0, .failure(let message)):
            awaitingHello = false
            NSLog("lulubot server 拒绝连接：%@", message)
            if serverURL == nil {
                // 被拒即停止
                stop()
                onRejected?(message)
            } else if hasReplacedServer {
                connection?.close()
            } else {
                replaceServer()
            }
        case .reply(let id, let reply):
            if id == pendingHandshakeSnapshotId {
                pendingHandshakeSnapshotId = nil
                if case .snapshot(let snapshot, let cursor) = reply, !isStopped {
                    self.cursor = cursor
                    onSnapshot?(snapshot)
                }
            }
            pending.removeValue(forKey: id)?.resume(returning: reply)
        }
    }

    /// 旧版本 server 仍在运行：请它退出，断开后拉起新版本
    private func replaceServer() {
        hasReplacedServer = true
        hasLaunchedServer = false
        connection?.send(ClientFrame(id: 0, request: .stopServer))
    }

    /// 握手阶段直接发出的请求
    private func sendDirect(_ request: EngineRequest, isHandshakeSnapshot: Bool = false) async -> EngineReply? {
        nextId += 1
        let id = nextId
        if isHandshakeSnapshot { pendingHandshakeSnapshotId = id }
        return try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EngineReply, Error>) in
            pending[id] = continuation
            connection?.send(ClientFrame(id: id, request: request))
        }
    }

    private func finishHandshake(generation current: Int, connection expected: FrameConnection?) async {
        func stillCurrent() -> Bool {
            current == generation && connection === expected && !isStopped
        }
        guard stillCurrent() else { return }
        var resumed = false
        if kind.subscribes {
            // 先补发，补不上再拉快照
            if let cursor, case .ok = await sendDirect(.resume(cursor)) { resumed = true }
            guard stillCurrent() else { return }
            if !resumed {
                guard case .snapshot = await sendDirect(.snapshot, isHandshakeSnapshot: true) else { return }
                guard stillCurrent() else { return }
            }
        }
        guard stillCurrent() else { return }
        isReady = true
        quietReconnectDeadline = nil
        if let started = connectStartedAt {
            logger.notice("已连上 \(String(describing: self.endpoint), privacy: .public)，用时 \(String(describing: ContinuousClock.now - started), privacy: .public)\(resumed ? "（补发）" : "（快照）", privacy: .public)")
            connectStartedAt = nil
        }
        onConnectionChange?(true)
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: true) }
        hasLaunchedServer = false
        failedLocalConnects = 0
        retryDelay = Self.initialRetryDelay
        let queued = outbox
        outbox.removeAll()
        for frame in queued { connection?.send(frame) }
    }

    private func connectionLost() {
        generation += 1
        connection = nil
        if awaitingHello, serverURL == nil {
            awaitingHello = false
            handshakeDrops += 1
            if handshakeDrops >= Self.maxHandshakeDrops {
                isStopped = true
                onRejected?(L("请更新电脑上的 \(L10n.appName) 后重试", "Update \(L10n.appName) on your computer and try again"))
            }
        }
        if let deadline = quietReconnectDeadline {
            // 主动重连的宽限期内不报断开，过了仍连不上才报
            if ContinuousClock.now >= deadline {
                quietReconnectDeadline = nil
                onConnectionChange?(false)
            }
        } else if isReady {
            onConnectionChange?(false)
        }
        isReady = false
        pendingHandshakeSnapshotId = nil
        failSentRequests()
        guard !isStopped else {
            outbox.removeAll()
            let waiters = readyWaiters.values
            readyWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: false) }
            return
        }
        if serverURL != nil {
            if !hasLaunchedServer {
                hasLaunchedServer = true
                failedLocalConnects = 0
                launchServer()
            } else {
                failedLocalConnects += 1
                if failedLocalConnects >= Self.maxLocalLaunchRetryConnects {
                    failedLocalConnects = 0
                    launchServer()
                }
            }
        }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
        let current = generation
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            // 等待期间已经主动重连过的，不再重复连接
            guard let self, self.generation == current else { return }
            self.connect()
        }
    }

    /// 已发出未应答的请求无法确认结果，直接失败；未发出的留在 outbox 等重连后补发
    private func failSentRequests() {
        let sentIds = isStopped ? Set(pending.keys) : Set(pending.keys).subtracting(outbox.map(\.id))
        for id in sentIds {
            pending.removeValue(forKey: id)?.resume(throwing: ClientError.disconnected)
        }
    }

    /// 以独立会话拉起 `lulubot server`（App 崩溃或被强杀时 server 不随之退出），输出写入 server.log
    private func launchServer() {
        guard let serverURL, FileManager.default.isExecutableFile(atPath: serverURL.path) else {
            NSLog("找不到 lulubot：%@", serverURL?.path ?? "nil")
            return
        }
        let logURL = EngineProtocol.logURL()
        // 日志目录不存在时打开日志失败，server 拉不起来
        try? FileManager.default.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let logPath = logURL.path
        #if canImport(Darwin)
        var attributes: posix_spawnattr_t?
        var actions: posix_spawn_file_actions_t?
        #else
        var attributes = posix_spawnattr_t()
        var actions = posix_spawn_file_actions_t()
        #endif
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        posix_spawn_file_actions_init(&actions)
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO)
        defer {
            posix_spawnattr_destroy(&attributes)
            posix_spawn_file_actions_destroy(&actions)
        }
        var pid: pid_t = 0
        let path = serverURL.path
        let argv: [UnsafeMutablePointer<CChar>?] = [
            strdup(path),
            strdup(EngineProtocol.serverSubcommand),
            nil
        ]
        defer { argv.forEach { free($0) } }
        // 继承当前环境，但剥离宿主 CLI / Agent 注入的污染变量
        let envp: [UnsafeMutablePointer<CChar>?] = ProcessEnvironmentSanitizer.sanitized(ProcessInfo.processInfo.environment)
            .map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        let status = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        if status != 0 {
            NSLog("拉起 lulubot server 失败：%d", status)
        }
    }
}
