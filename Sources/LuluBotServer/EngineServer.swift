import Foundation
import LuluBotCore
import LuluBotKit
import NIOCore
import NIOPosix

/// 对外提供 `BotEngine`：处理请求、广播事件，Mac 系统能力转给 App 执行
@MainActor
public final class EngineServer {
    public enum ServerError: LocalizedError {
        case alreadyRunning(String)

        public var errorDescription: String? {
            switch self {
            case .alreadyRunning(let path): return "已有 lulubot-server 在 \(path) 上运行"
            }
        }
    }

    /// 回复后再退出进程的等待时间（让应答写出去）
    private static let exitDelay: Duration = .milliseconds(100)
    /// 等待 App 执行 Mac 系统能力的上限（含系统授权弹窗）
    private static let macInvokeTimeout: Duration = .seconds(60)
    /// 钥匙串访问串行队列：可能弹出系统授权框并长时间阻塞，统一放这里执行，不占主线程
    private static let secretQueue = DispatchQueue(label: "com.maskzh.LuluBot.secret-access")

    public let engine: BotEngine
    let socketURL: URL
    /// 启动参数 `--listen` 指定的 WebSocket 监听地址（优先于设置里的远程访问地址）
    private let listenAddress: (host: String, port: Int)?
    /// `--listen` 的 WebSocket 监听
    private var webSocketListener: Channel?
    /// 远程访问开关打开时的回环 WebSocket 监听（独立节点转发进来）
    private var remoteAccessListener: Channel?
    /// 远程访问监听的端口
    private let remoteAccessPort: Int
    /// 远程访问打开时托管的独立 Tailscale 节点
    let tailnet: TailnetNode
    private let build: String
    private var listeners: [Channel] = []
    /// 本机 MCP 入口端口（nil 不开启，测试传 0 取随机端口）
    let mcpPort: Int?
    /// 本机 MCP 入口的 HTTP 监听
    var mcpListener: Channel?
    /// 单实例锁的文件描述符（进程存活期间一直持有，退出时由系统释放）
    private var instanceLockFD: Int32?
    private var clients: [ObjectIdentifier: FrameConnection] = [:]
    /// 已握手客户端的类型
    private var clientKinds: [ObjectIdentifier: ClientKind] = [:]
    /// 订阅事件的客户端
    private var subscribers: Set<ObjectIdentifier> = []
    private var eventLog = EventLog()
    /// 在线的 App（Mac 系统能力提供者），最近连上的在最后
    private var macProviders: [ObjectIdentifier] = []
    /// 转给 App 执行、等待回传的 Mac 系统能力调用（请求 id → 提供者与等待方）
    private var pendingMacCalls: [String: (provider: ObjectIdentifier, continuation: CheckedContinuation<String, Error>)] = [:]
    /// 语音转文字（测试替换成假实现）
    var transcriber: SpeechTranscriber
    /// 密钥读取（环境变量优先，其次钥匙串）；测试替换成内存实现
    var secrets: Secrets
    /// 密钥状态缓存：后台读到后写入，避免每个请求都读钥匙串
    private var secretStatuses: [String: SecretStatus] = [:]

    public init(
        engine: BotEngine,
        socketURL: URL,
        build: String,
        listenAddress: (host: String, port: Int)? = nil,
        remoteAccessPort: Int = EngineProtocol.defaultPort,
        mcpPort: Int? = nil,
        // 测试注入假的辅助进程；缺省按安装位置查找
        tailnetExecutableURL: URL? = nil,
        // 缺省不碰系统钥匙串（测试进程读钥匙串会弹授权框卡死），正式入口传 systemSecretStore()
        secretStore: any SecretStore = UnavailableSecretStore()
    ) {
        self.engine = engine
        let secrets = Secrets(store: secretStore, environment: ProcessInfo.processInfo.environment)
        self.secrets = secrets
        transcriber = .live(secrets: secrets)
        tailnet = TailnetNode(executableURL: tailnetExecutableURL ?? TailnetNode.defaultExecutableURL, stateDirectory: engine.store.rootURL.appendingPathComponent("tailnet", isDirectory: true))
        self.remoteAccessPort = remoteAccessPort
        self.mcpPort = mcpPort
        self.socketURL = socketURL
        self.build = build
        self.listenAddress = listenAddress
    }

    /// 系统密钥存储：Apple 平台用登录钥匙串，其它平台只能依赖环境变量
    public static func systemSecretStore() -> any SecretStore {
        #if os(macOS)
        KeychainSecretStore()
        #else
        UnavailableSecretStore()
        #endif
    }

    /// 实际监听的 WebSocket / HTTP 端口
    var webSocketPort: Int? { (webSocketListener ?? remoteAccessListener)?.localAddress?.port }

    /// 本地版本化 Artifacts 存储
    var artifactStore: ArtifactStore { ArtifactStore(rootURL: engine.store.rootURL) }

    /// 当前可用于打开 Artifacts 的本机 HTTP 基址（未开启 HTTP 监听时为 nil）
    var artifactLocalBaseURL: String? {
        guard let port = webSocketPort else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    /// 上传目录（启动时清空）
    var uploadsURL: URL { engine.store.rootURL.appendingPathComponent("uploads", isDirectory: true) }

    /// 开始监听并启动引擎（同一路径上已有 server 在运行时抛错）
    public func start() throws {
        let path = socketURL.path
        if Self.isServing(path: path) { throw ServerError.alreadyRunning(path) }
        // 数据目录可能不存在
        try FileManager.default.createDirectory(at: socketURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 两个客户端同时拉起 server 时，「检查 socket 再绑定」不是原子的，后起的会删掉先起的 socket 文件，
        // 先起的成了孤儿却还占着远程访问端口（手机连到它，收不到另一个 server 写入的回复）；用文件锁保证只有一个
        let lockFD = open(path + ".lock", O_CREAT | O_RDWR, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
            if lockFD >= 0 { close(lockFD) }
            throw ServerError.alreadyRunning(path)
        }
        instanceLockFD = lockFD
        let accept: EngineListener.Accept = { [weak self] connection in self?.accept(connection) }
        listeners.append(try EngineListener.bindUnix(path: path, onAccept: accept))
        // 只允许当前用户连接
        chmod(path, 0o600)
        if let listenAddress {
            webSocketListener = try EngineListener.bindWebSocket(
                host: listenAddress.host,
                port: listenAddress.port,
                artifactStore: artifactStore,
                onAccept: accept
            )
        }
        try? FileManager.default.removeItem(at: uploadsURL)
        startMCPListener()

        // 启动时先用环境变量判断语音识别可用性；钥匙串放后台读（可能弹授权框阻塞）
        engine.speechRecognitionAvailable = Secrets(store: UnavailableSecretStore(), environment: secrets.environment)
            .status(named: SecretName.deepseekAPIKey).isConfigured
        engine.onEvent = { [weak self] event in self?.broadcast(event) }
        engine.start()
        applyRemoteAccessSetting()
        refreshSecretStatus()
    }

    /// 在后台串行队列执行可能阻塞的钥匙串访问
    private static func onSecretQueue<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            secretQueue.async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }

    /// 后台读取密钥状态，读到后更新缓存与语音识别可用性（变化时经 engine 广播）
    private func refreshSecretStatus() {
        let name = SecretName.deepseekAPIKey
        let secrets = secrets
        Task { @MainActor [weak self] in
            guard let status = try? await Self.onSecretQueue({ secrets.status(named: name) }),
                  let self, self.secretStatuses[name] == nil else { return }
            self.secretStatuses[name] = status
            if self.engine.speechRecognitionAvailable != status.isConfigured {
                self.engine.speechRecognitionAvailable = status.isConfigured
            }
        }
    }

    /// 密钥状态：优先读缓存，未命中时在后台读钥匙串并缓存
    private func secretStatus(named name: String) async throws -> SecretStatus {
        if let cached = secretStatuses[name] { return cached }
        let secrets = secrets
        let status = try await Self.onSecretQueue { secrets.status(named: name) }
        // 等待期间可能已被启动刷新或 setSecret 写入，以先写入的为准
        if let cached = secretStatuses[name] { return cached }
        secretStatuses[name] = status
        return status
    }

    /// 节点名：电脑名-lulubot（Linux 取主机名）
    private static var defaultTailnetHostname: String {
        #if os(macOS)
        TailnetHostname.thisMac
        #else
        TailnetHostname.make(deviceName: ProcessInfo.processInfo.hostName)
        #endif
    }

    /// 按远程访问开关启停回环监听与独立节点（`--listen` 启动时以参数为准，不受开关影响）
    private func applyRemoteAccessSetting() {
        guard listenAddress == nil else { return }
        let settings = engine.featureSettings
        let enabled = settings.enableRemoteAccess
        tailnet.apply(enabled ? TailnetNode.Config(
            hostname: Self.defaultTailnetHostname,
            targetPort: remoteAccessPort
        ) : nil)
        guard enabled != (remoteAccessListener != nil) else { return }
        remoteAccessListener?.close(promise: nil)
        remoteAccessListener = nil
        guard enabled else { return }
        do {
            remoteAccessListener = try EngineListener.bindWebSocket(
                host: "127.0.0.1",
                port: remoteAccessPort,
                artifactStore: artifactStore,
                onAccept: { [weak self] in self?.accept($0) }
            )
        } catch {
            engine.onEvent?(.toast(L("远程访问监听失败：\(error.localizedDescription)", "Remote access failed to listen: \(error.localizedDescription)")))
        }
    }

    private func accept(_ client: FrameConnection) {
        let key = ObjectIdentifier(client)
        clients[key] = client
        client.start(
            onFrame: { [weak self, weak client] data in
                guard let self, let client else { return }
                guard let frame = try? EngineProtocol.decode(ClientFrame.self, from: data) else {
                    // 无法识别即断开
                    if client.isRemote { client.close() }
                    return
                }
                self.handle(frame, from: client)
            },
            onClose: { [weak self] in self?.clientClosed(key) }
        )
    }

    private func clientClosed(_ key: ObjectIdentifier) {
        if let client = clients[key], client.isRemote, let kind = clientKinds[key] {
            print("远程客户端断开：\(kind.rawValue)，来自 \(client.peer)")
        }
        clients.removeValue(forKey: key)
        clientKinds.removeValue(forKey: key)
        subscribers.remove(key)
        macProviders.removeAll { $0 == key }
        for (id, call) in pendingMacCalls where call.provider == key {
            pendingMacCalls.removeValue(forKey: id)
            call.continuation.resume(throwing: ToolError("Lulu Bot 主应用已断开，请重试"))
        }
    }

    private func broadcast(_ event: EngineEvent) {
        if case .featureSettings = event { applyRemoteAccessSetting() }
        guard let data = eventLog.append(event) else { return }
        for key in subscribers { clients[key]?.send(encoded: data) }
    }

    private func handle(_ frame: ClientFrame, from client: FrameConnection) {
        let key = ObjectIdentifier(client)
        // 同步处理，保证订阅不漏事件
        if case .hello(let version, let clientBuild, let kind, _) = frame.request {
            let reply = hello(version: version, kind: kind, from: client)
            if client.isRemote {
                if case .failure(let reason) = reply {
                    print("远程客户端握手被拒：\(kind.rawValue)，构建 \(clientBuild)，来自 \(client.peer)：\(reason)")
                } else {
                    print("远程客户端已连接：\(kind.rawValue)，构建 \(clientBuild)，来自 \(client.peer)")
                }
            }
            client.send(ServerFrame.reply(id: frame.id, reply))
            if case .failure = reply, client.isRemote { client.close() }
            return
        }
        // 远程连接须先握手
        guard clientKinds[key] != nil || !client.isRemote else {
            client.send(ServerFrame.reply(id: frame.id, .failure("未握手")))
            client.close()
            return
        }
        switch frame.request {
        case .snapshot:
            engine.refreshRexInstalledStatus()
            client.send(ServerFrame.reply(id: frame.id, .snapshot(engine.snapshot, cursor: eventLog.cursor)))
            subscribers.insert(key)
            return
        case .resume(let cursor):
            engine.refreshRexInstalledStatus()
            guard let missed = eventLog.events(after: cursor) else {
                client.send(ServerFrame.reply(id: frame.id, .failure("事件位置已过期")))
                return
            }
            for data in missed { client.send(encoded: data) }
            // 无论游标后是否有新事件，均以当前游标位补发最新宿主机 Rex 状态，兜底旧缓存客户端与静默续传
            client.send(ServerFrame.event(.rexInstalled(engine.isRexInstalled), seq: eventLog.cursor.seq))
            client.send(ServerFrame.reply(id: frame.id, .ok))
            subscribers.insert(key)
            return
        case .macResult(let response):
            guard let call = pendingMacCalls.removeValue(forKey: response.id) else { break }
            if response.ok {
                call.continuation.resume(returning: response.output)
            } else {
                call.continuation.resume(throwing: ToolError(response.output))
            }
        default:
            break
        }
        Task { @MainActor in
            let reply = await perform(frame.request)
            client.send(ServerFrame.reply(id: frame.id, reply))
            switch frame.request {
            case .stopServer, .shutdown:
                try? await Task.sleep(for: Self.exitDelay)
                        try? FileManager.default.removeItem(at: socketURL)
                exit(0)
            default:
                break
            }
        }
    }

    private func perform(_ request: EngineRequest) async -> EngineReply {
        do {
            switch request {
            case .hello, .snapshot, .resume: break
            case .refreshBotStates: await engine.refreshBotStates()
            case .reload: engine.storeDidChange()
            case .stopServer: engine.stop()
            case .shutdown: engine.shutdown()

            case .updateFeatureSettings(let settings): engine.updateFeatureSettings(settings)
            case .updateBot(let bot): engine.updateBot(bot)
            case .deleteBot(let bot): engine.deleteBot(bot)
            case .resetBotContext(let bot): engine.resetBotContext(bot)
            case .switchBotAgent(let bot, let agent): engine.switchBotAgent(bot, to: agent)
            case .createLead(let agent): return .bot(try engine.createLead(agent: agent))
            case .makeLead(let bot): engine.makeLead(bot)
            case .createBot(let agent): return .bot(try engine.createBot(agent: agent))
            case .updateAgent(let agent): engine.updateAgent(agent)
            case .removeAgent(let agent): engine.removeAgent(agent)
            case .stopSubagent(let name): engine.stopSubagent(name: name)
            case .tailnetStatus: return .tailnetStatus(tailnet.status)
            case .tailnetLogout:
                tailnet.logout()
                return .ok
            case .openInRex(let bot, let subagentName):
                _ = try await invokeMac(SystemActionRequest(
                    action: SystemActionRequest.openInRexAction,
                    arguments: subagentName.map { [SystemActionRequest.subagentArgument: $0] } ?? [:],
                    botId: bot.id, botName: bot.name
                ))

            case .answerBlocked(let bot, let text): engine.answerBlocked(bot, text: text)
            case .respondToPermission(let bot, let allow): engine.respondToPermission(bot, allow: allow)
            case .submitSurfaceAction(let surface, let actionName, let context, let data):
                engine.submitSurfaceAction(surface, actionName: actionName, context: context, data: data)
            case .dismissSurface(let surface): engine.dismissSurface(surface)

            case .dispatchUserMessage(let bot, let prompt, let displayPrompt, let segments, let attachments, let sendNow):
                try engine.dispatchUserMessage(
                    to: bot,
                    prompt: prompt,
                    displayPrompt: displayPrompt,
                    segments: segments,
                    attachments: attachments,
                    sendNow: sendNow ?? false
                )
            case .retryTask(let task): engine.retryTask(task)
            case .cancelTask(let task): engine.cancelTask(task)
            case .stopConversation(let id): engine.stopConversation(id)

            case .arrangeRail(let order): engine.arrangeRail(order)
            case .markRead(let conversationId, let date): engine.markRead(conversationId: conversationId, at: date)
            case .markUnread(let conversationId): engine.markUnread(conversationId: conversationId)
            case .createGroup(let name, let memberIds): return .group(try engine.createGroup(name: name, memberIds: memberIds))
            case .deleteGroup(let group): engine.deleteGroup(group)
            case .renameGroup(let group, let name): engine.renameGroup(group, to: name)
            case .removeMember(let bot, let group): engine.removeMember(bot, from: group)
            case .postGroupMessage(let groupId, let prompt, let segments, let attachments):
                try engine.postGroupMessage(groupId: groupId, prompt: prompt, segments: segments, attachments: attachments)

            case .runScheduleNow(let schedule): engine.runScheduleNow(schedule)
            case .toggleScheduleEnabled(let schedule): engine.toggleScheduleEnabled(schedule)
            case .deleteSchedule(let schedule): engine.deleteSchedule(schedule)

            case .updateIMChannel(let config, let bot): engine.updateIMChannel(config, for: bot)
            case .removeIMChannel(let id, let bot): engine.removeIMChannel(id: id, for: bot)
            case .testIMConnection(let config): return .imTest(try await engine.testIMConnection(config))

            case .mcpSession(let botId, let cwds, let sessionKey):
                return .mcpSession(mcpSession(botId: botId, cwds: cwds, sessionKey: sessionKey))
            case .mcpCall(let botId, let sessionKey, let tool, let arguments):
                return .text(try await callTool(botId: botId, sessionKey: sessionKey, tool: tool, arguments: arguments))
            case .hook(let botId, let sessionKey, let payload):
                engine.handleHook(botId: botId, sessionKey: sessionKey, payload: payload)
            case .statusLine(let botId, let sessionKey, let payload):
                engine.handleStatusLine(botId: botId, sessionKey: sessionKey, payload: payload)
            case .refreshBotUsage(let botId):
                await engine.refreshBotUsage(botId: botId)
            case .macResult:
                break
            case .readFile(let path, let offset, let length):
                return try readFile(path: path, offset: offset, length: length)
            case .uploadFile(let uploadId, let name, let offset, let data, let isLast):
                if let path = try receiveUpload(uploadId: uploadId, name: name, offset: offset, data: data, isLast: isLast) {
                    return .text(path)
                }
            case .taskHistory(let conversationId, let beforeTaskId, let limit):
                return .taskHistory(await engine.taskHistory(
                    conversationId: conversationId, beforeTaskId: beforeTaskId, limit: limit
                ))
            case .transcribeAudio(let wav):
                return .text(try await transcriber.transcribe(wav))
            case .secretStatus(let name):
                return .secretStatus(try await secretStatus(named: name))
            case .setSecret(let name, let value):
                let secrets = secrets
                // 写入与读回放同一次后台执行，保证读到的是刚写入的状态
                let status = try await Self.onSecretQueue {
                    try secrets.set(value, named: name)
                    return secrets.status(named: name)
                }
                secretStatuses[name] = status
                // 密钥变化后立即更新并推送语音识别可用性
                if name == SecretName.deepseekAPIKey {
                    engine.speechRecognitionAvailable = status.isConfigured
                }
                return .secretStatus(status)
            }
            return .ok
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// 校验协议版本并登记客户端
    private func hello(version: Int, kind: ClientKind, from client: FrameConnection) -> EngineReply {
        guard version == EngineProtocol.version else {
            return .failure("协议版本不一致：server \(EngineProtocol.version)，客户端 \(version)")
        }
        let key = ObjectIdentifier(client)
        clientKinds[key] = kind
        if kind == .app {
            macProviders.removeAll { $0 == key }
            macProviders.append(key)
        }
        return .hello(protocolVersion: EngineProtocol.version, build: build)
    }

    /// 读 server 上文件的一段
    private func readFile(path: String, offset: Int, length: Int) throws -> EngineReply {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let totalSize = Int(try handle.seekToEnd())
        try handle.seek(toOffset: UInt64(min(max(offset, 0), totalSize)))
        let data = try handle.read(upToCount: min(max(length, 0), EngineClient.fileChunkSize)) ?? Data()
        return .fileChunk(data, totalSize: totalSize)
    }

    /// 写入上传分块，最后一块返回路径
    private func receiveUpload(uploadId: String, name: String, offset: Int, data: Data, isLast: Bool) throws -> String? {
        // 只取文件名，防止越界
        let safeId = uploadId.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        let safeName = (name as NSString).lastPathComponent
        guard !safeId.isEmpty, !safeName.isEmpty, safeName != "..", safeName != "." else { throw ToolError("上传文件名不合法") }
        let directory = uploadsURL.appendingPathComponent(safeId, isDirectory: true)
        let fileURL = directory.appendingPathComponent(safeName)
        if offset == 0 {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
        return isLast ? fileURL.path : nil
    }

    /// 在后台以调用方身份执行 MCP 工具（工具里有同步的 herdr 调用与长时间等待，不能占住主线程）

    /// 把 Mac 系统能力调用转给最近连上的 App 执行并等待结果
    func invokeMac(_ request: SystemActionRequest) async throws -> String {
        guard let provider = macProviders.last, let client = clients[provider] else {
            throw ToolError("Lulu Bot 主应用未连接，无法使用 Mac 系统能力，请确认 Lulu Bot 已打开")
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingMacCalls[request.id] = (provider, continuation)
            client.send(ServerFrame.invoke(request))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.macInvokeTimeout)
                self?.pendingMacCalls.removeValue(forKey: request.id)?
                    .continuation.resume(throwing: ToolError("Lulu Bot 主应用未响应，请确认 Lulu Bot 已打开并在菜单栏运行"))
            }
        }
    }

    /// 该路径上是否已有进程在监听（能连上即视为在运行）
    static func isServing(path: String) -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { return false }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) == 0 }
        }
    }
}

/// 不持久化的密钥存储：非 Apple 平台与测试缺省使用，密钥只能通过环境变量提供
public struct UnavailableSecretStore: SecretStore {
    public init() {}

    public func storedValue(named name: String) throws -> String? { nil }

    public func storeValue(_ value: String?, named name: String) throws {
        guard value?.isEmpty != false else {
            throw SecretError.storageUnavailable
        }
    }
}
