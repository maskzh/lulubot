import Foundation
import LuluBotCore

/// lulubot-server 的客户端：连接、握手、发请求，断线自动重连。
/// App 类客户端（带 serverURL）还负责拉起 / 替换 server、拉快照、收事件并执行 Mac 系统能力；
/// 工具类客户端（lulubot-mcp、钩子、CLI）不拉起也不替换 server，握手被拒即停止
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

    private let socketURL: URL
    private let serverURL: URL?
    private let kind: ClientKind
    private let codec = FrameCodec()

    /// 每次（重新）连上后的全量状态
    public var onSnapshot: ((EngineSnapshot) -> Void)?
    public var onEvent: ((EngineEvent) -> Void)?
    /// 执行 server 转来的 Mac 系统能力调用（仅 App）
    public var onInvoke: ((SystemActionRequest) async -> SystemActionResponse)?

    private var connection: FrameConnection?
    private var isReady = false
    private var nextId = 0
    private var pending: [Int: CheckedContinuation<EngineReply, Error>] = [:]
    /// 握手完成前发起的请求
    private var outbox: [ClientFrame] = []
    private var retryDelay = initialRetryDelay
    /// 本次运行已拉起过 server（连不上时只拉起一次，之后只重试连接）
    private var hasLaunchedServer = false
    /// 本次运行已替换过旧版本 server（避免构建标识对不上时反复替换）
    private var hasReplacedServer = false
    private var isStopped = false
    /// 等待首次握手完成的调用方
    private var readyWaiters: [Int: CheckedContinuation<Bool, Never>] = [:]
    private var nextWaiterId = 0

    public init(
        socketURL: URL = EngineProtocol.socketURL(),
        serverURL: URL? = EngineProtocol.bundledServerURL(),
        kind: ClientKind = .app
    ) {
        self.socketURL = socketURL
        self.serverURL = serverURL
        self.kind = kind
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

    // MARK: - 连接与握手

    private func connect() {
        guard !isStopped else { return }
        let connection = FrameConnection.unix(path: socketURL.path)
        self.connection = connection
        connection.start(
            onReady: { [weak self] in self?.handshake() },
            onData: { [weak self] buffer in
                guard let self else { return }
                for frame in self.codec.decodeLines(ServerFrame.self, from: &buffer) {
                    self.handle(frame)
                }
            },
            onClose: { [weak self] in self?.connectionClosed(connection) }
        )
    }

    /// 握手与控制帧固定用 id 0，普通请求从 1 开始
    private func handshake() {
        connection?.send(ClientFrame(id: 0, request: .hello(protocolVersion: EngineProtocol.version, build: expectedBuild, client: kind)))
    }

    private var expectedBuild: String {
        serverURL.map(EngineProtocol.buildId(of:)) ?? "unknown"
    }

    private func handle(_ frame: ServerFrame) {
        switch frame {
        case .event(let event):
            onEvent?(event)
        case .invoke(let request):
            Task { @MainActor in
                let response = await onInvoke?(request)
                    ?? SystemActionResponse(id: request.id, ok: false, output: "该客户端不提供 Mac 系统能力")
                _ = try? await self.request(.macResult(response))
            }
        case .reply(0, .hello(_, let build)):
            if build != expectedBuild, serverURL != nil, !hasReplacedServer {
                replaceServer()
                return
            }
            Task { await self.finishHandshake() }
        case .reply(0, .failure(let message)):
            NSLog("lulubot-server 拒绝连接：%@", message)
            if serverURL == nil {
                // 工具类客户端不替换 server，被拒即停止
                isStopped = true
                connection?.close()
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

    private func finishHandshake() async {
        if kind == .app {
            nextId += 1
            let id = nextId
            let reply = try? await withCheckedThrowingContinuation { (continuation: CheckedContinuation<EngineReply, Error>) in
                pending[id] = continuation
                connection?.send(ClientFrame(id: id, request: .snapshot))
            }
            guard case .snapshot(let snapshot) = reply else { return }
            onSnapshot?(snapshot)
        }
        isReady = true
        let waiters = readyWaiters.values
        readyWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: true) }
        hasLaunchedServer = false
        retryDelay = Self.initialRetryDelay
        let queued = outbox
        outbox.removeAll()
        for frame in queued { connection?.send(frame) }
    }

    private func connectionClosed(_ closed: FrameConnection) {
        guard connection === closed else { return }
        connection = nil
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
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
        var actions: posix_spawn_file_actions_t?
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
        let status = posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        if status != 0 {
            NSLog("拉起 lulubot-server 失败：%d", status)
        }
    }
}
