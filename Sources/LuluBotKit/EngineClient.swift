import Foundation
import LuluBotCore

/// lulubot-server 的客户端：连接、握手、发请求，断线自动重连。
/// App 类客户端拉快照、收事件并执行 Mac 系统能力；连本机时（带 serverURL）还负责拉起 / 替换 server。
/// 工具类客户端（lulubot-mcp、钩子、CLI）不拉起也不替换 server，握手被拒即停止。
/// 远程连接（WebSocket）凭配对码 / 令牌握手，被拒即停止，不拉起也不替换 server
@MainActor
public final class EngineClient {
    public enum ClientError: LocalizedError {
        case disconnected
        case failure(String)

        public var errorDescription: String? {
            switch self {
            case .disconnected: return L("与鹿鹿后台服务的连接已断开", "Lost connection to the LuluBot server")
            case .failure(let message): return message
            }
        }
    }

    /// 首次重连等待（秒）
    private static let initialRetryDelay: Double = 0.2
    /// 重连等待上限（秒）
    private static let maxRetryDelay: Double = 2
    /// 远程读写文件的分块大小
    package static let fileChunkSize = 4 << 20

    public let endpoint: EngineEndpoint
    private let serverURL: URL?
    private let kind: ClientKind
    /// 远程握手凭据：配对成功后自动换成新发的令牌
    public var credential: Credential?

    /// 每次重连后拿不到补发时的全量状态
    public var onSnapshot: ((EngineSnapshot) -> Void)?
    public var onEvent: ((EngineEvent) -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 App）
    public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?
    /// 远程配对成功、server 发来新令牌（调用方需持久化）
    public var onTokenIssued: ((String) -> Void)?
    /// 握手被拒（令牌失效、配对码错误、协议版本不一致等），之后不再重连
    public var onRejected: ((String) -> Void)?
    /// 连接状态变化（握手完成为 true，断开为 false）
    public var onConnectionChange: ((Bool) -> Void)?

    private var connection: FrameConnection?
    /// 每次发起连接递增，丢弃过期的连接结果
    private var generation = 0
    public private(set) var isReady = false
    private var nextId = 0
    private var pending: [Int: CheckedContinuation<EngineReply, Error>] = [:]
    /// 握手完成前发起的请求
    private var outbox: [ClientFrame] = []
    private var retryDelay = initialRetryDelay
    /// 已收到的事件位置，重连时据此补发
    private var cursor: EventCursor?
    /// 本次运行已拉起过 server（连不上时只拉起一次，之后只重试连接）
    private var hasLaunchedServer = false
    /// 本次运行已替换过旧版本 server（避免构建标识对不上时反复替换）
    private var hasReplacedServer = false
    private var isStopped = false
    /// 等待首次握手完成的调用方
    private var readyWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiterId = 0

    public init(
        endpoint: EngineEndpoint = .unix(path: EngineProtocol.socketURL().path),
        serverURL: URL? = EngineProtocol.bundledServerURL(),
        kind: ClientKind = .app,
        credential: Credential? = nil
    ) {
        self.endpoint = endpoint
        // 远程 server 由远端自己管理，不拉起也不替换
        self.serverURL = endpoint.isRemote ? nil : serverURL
        self.kind = kind
        self.credential = credential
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

    public func start() {
        isStopped = false
        connect()
    }

    /// 断开且不再重连（切换连接目标时用）
    public func stop() {
        isStopped = true
        generation += 1
        connection?.close()
    }

    /// 发请求并等待应答；server 返回失败时抛出
    @discardableResult
    public func request(_ request: EngineRequest) async throws -> EngineReply {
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

    /// 请 server 彻底退出（菜单栏「退出鹿鹿」）并等它应答，之后不再重连
    public func shutdownServer() async {
        let connected = isReady
        isStopped = true
        guard connected else { return }
        _ = try? await request(.shutdown)
    }

    // MARK: - 远程文件

    /// 读取 server 上的文件全部内容
    public func readFile(path: String) async throws -> Data {
        var data = Data()
        while true {
            guard case .fileChunk(let chunk, let totalSize) = try await request(.readFile(path: path, offset: data.count, length: Self.fileChunkSize)) else {
                throw ClientError.failure(L("server 应答格式不对", "Unexpected server reply"))
            }
            data.append(chunk)
            if chunk.isEmpty || data.count >= totalSize { return data }
        }
    }

    /// 把本机文件上传到 server，返回它在 server 上的路径
    public func upload(fileURL: URL) async throws -> String {
        let data = try Data(contentsOf: fileURL)
        let uploadId = UUID().uuidString
        var offset = 0
        repeat {
            let end = min(offset + Self.fileChunkSize, data.count)
            let isLast = end == data.count
            let reply = try await request(.uploadFile(uploadId: uploadId, name: fileURL.lastPathComponent, offset: offset, data: data.subdata(in: offset..<end), isLast: isLast))
            if isLast {
                guard case .text(let path) = reply else { throw ClientError.failure(L("server 应答格式不对", "Unexpected server reply")) }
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
        let endpoint = endpoint
        Task { @MainActor [weak self] in
            let result: Result<FrameConnection, Error>
            do { result = .success(try await FrameConnection.connect(to: endpoint)) } catch { result = .failure(error) }
            guard let self, current == self.generation, !self.isStopped else {
                if case .success(let connection) = result { connection.close() }
                return
            }
            switch result {
            case .success(let connection):
                self.connection = connection
                connection.start(
                    onFrame: { [weak self] data in
                        guard let frame = try? JSONDecoder().decode(ServerFrame.self, from: data) else { return }
                        self?.handle(frame)
                    },
                    onClose: { [weak self, weak connection] in
                        guard let self, let connection, self.connection === connection else { return }
                        self.connectionLost()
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
        let credential = endpoint.isRemote ? credential : nil
        connection?.send(ClientFrame(id: 0, request: .hello(protocolVersion: EngineProtocol.version, build: expectedBuild, client: kind, credential: credential)))
    }

    private var expectedBuild: String {
        serverURL.map(EngineProtocol.buildId(of:)) ?? "unknown"
    }

    private func handle(_ frame: ServerFrame) {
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
        case .reply(0, .hello(_, let build, let issuedToken)):
            if build != expectedBuild, serverURL != nil, !hasReplacedServer {
                replaceServer()
                return
            }
            if let issuedToken {
                credential = .token(issuedToken)
                onTokenIssued?(issuedToken)
            }
            Task { await self.finishHandshake() }
        case .reply(0, .failure(let message)):
            NSLog("lulubot-server 拒绝连接：%@", message)
            if serverURL == nil {
                // 工具类与远程客户端不替换 server，被拒即停止
                isStopped = true
                connection?.close()
                onRejected?(message)
            } else if hasReplacedServer {
                connection?.close()
            } else {
                replaceServer()
            }
        case .reply(let id, let reply):
            pending.removeValue(forKey: id)?.resume(returning: reply)
        }
    }

    /// 旧版本 server 仍在运行：请它退出，断开后拉起新版本
    private func replaceServer() {
        hasReplacedServer = true
        hasLaunchedServer = false
        connection?.send(ClientFrame(id: 0, request: .stopServer))
    }

    /// 握手后、放行普通请求前直接发出的请求
    private func sendDirect(_ request: EngineRequest) async -> EngineReply? {
        nextId += 1
        let id = nextId
        return try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EngineReply, Error>) in
            pending[id] = continuation
            connection?.send(ClientFrame(id: id, request: request))
        }
    }

    private func finishHandshake() async {
        if kind == .app {
            // 先尝试从上次的位置补发事件，补不上（server 重启、离线太久）再拉全量
            var resumed = false
            if let cursor, case .ok = await sendDirect(.resume(cursor)) { resumed = true }
            if !resumed {
                guard case .snapshot(let snapshot, let cursor) = await sendDirect(.snapshot) else { return }
                self.cursor = cursor
                onSnapshot?(snapshot)
            }
        }
        isReady = true
        onConnectionChange?(true)
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: true) }
        hasLaunchedServer = false
        retryDelay = Self.initialRetryDelay
        let queued = outbox
        outbox.removeAll()
        for frame in queued { connection?.send(frame) }
    }

    private func connectionLost() {
        connection = nil
        if isReady { onConnectionChange?(false) }
        isReady = false
        // 已发出未应答的请求无法确认结果，直接失败；未发出的留在 outbox 等重连后补发
        let sentIds = isStopped ? Set(pending.keys) : Set(pending.keys).subtracting(outbox.map(\.id))
        for id in sentIds {
            pending.removeValue(forKey: id)?.resume(throwing: ClientError.disconnected)
        }
        guard !isStopped else {
            outbox.removeAll()
            let waiters = readyWaiters.values
            readyWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: false) }
            return
        }
        if !hasLaunchedServer, serverURL != nil {
            hasLaunchedServer = true
            launchServer()
        }
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, Self.maxRetryDelay)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            self?.connect()
        }
    }

    /// 以独立会话拉起 server（App 崩溃或被强杀时 server 不随之退出），输出写入 server.log
    private func launchServer() {
        guard let serverURL, FileManager.default.isExecutableFile(atPath: serverURL.path) else {
            NSLog("找不到 lulubot-server：%@", serverURL?.path ?? "nil")
            return
        }
        let logPath = EngineProtocol.logURL().path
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
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), nil]
        defer { argv.forEach { free($0) } }
        // 继承当前进程环境（Swift 6 下全局 environ 不是并发安全的，改从 ProcessInfo 复制）
        let envp: [UnsafeMutablePointer<CChar>?] = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { envp.forEach { free($0) } }
        let status = posix_spawn(&pid, path, &actions, &attributes, argv, envp)
        if status != 0 {
            NSLog("拉起 lulubot-server 失败：%d", status)
        }
    }
}
