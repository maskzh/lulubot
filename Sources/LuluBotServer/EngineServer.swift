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
    private let mcpPort: Int?
    /// 本机 MCP 入口的 HTTP 监听
    private var mcpListener: Channel?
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

    public init(
        engine: BotEngine,
        socketURL: URL,
        build: String,
        listenAddress: (host: String, port: Int)? = nil,
        remoteAccessPort: Int = EngineProtocol.defaultPort,
        mcpPort: Int? = nil,
        // 测试注入假的辅助进程；缺省按安装位置查找
        tailnetExecutableURL: URL? = nil
    ) {
        self.engine = engine
        tailnet = TailnetNode(executableURL: tailnetExecutableURL ?? TailnetNode.defaultExecutableURL, stateDirectory: engine.store.rootURL.appendingPathComponent("tailnet", isDirectory: true))
        self.remoteAccessPort = remoteAccessPort
        self.mcpPort = mcpPort
        self.socketURL = socketURL
        self.build = build
        self.listenAddress = listenAddress
    }

    /// 实际监听的 WebSocket / HTTP 端口
    var webSocketPort: Int? { (webSocketListener ?? remoteAccessListener)?.localAddress?.port }

    /// 本地版本化 Artifacts 存储
    var artifactStore: ArtifactStore { ArtifactStore(rootURL: engine.store.rootURL) }

    /// 当前可用于打开 Artifacts 的本机 HTTP 基址（未开启 HTTP 监听时为 nil）
    private var artifactLocalBaseURL: String? {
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

        engine.onEvent = { [weak self] event in self?.broadcast(event) }
        engine.start()
        applyRemoteAccessSetting()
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
                guard let frame = try? JSONDecoder().decode(ClientFrame.self, from: data) else {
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
        if case .hello(let version, let clientBuild, let kind) = frame.request {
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

            case .dispatchUserMessage(let bot, let prompt, let displayPrompt, let segments, let context):
                try engine.dispatchUserMessage(to: bot, prompt: prompt, displayPrompt: displayPrompt, segments: segments, context: context)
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
            case .postGroupMessage(let groupId, let prompt, let segments, let context):
                try engine.postGroupMessage(groupId: groupId, prompt: prompt, segments: segments, context: context)

            case .runScheduleNow(let schedule): engine.runScheduleNow(schedule)
            case .toggleScheduleEnabled(let schedule): engine.toggleScheduleEnabled(schedule)
            case .deleteSchedule(let schedule): engine.deleteSchedule(schedule)

            case .updateIMChannel(let config, let bot): engine.updateIMChannel(config, for: bot)
            case .removeIMChannel(let id, let bot): engine.removeIMChannel(id: id, for: bot)
            case .testIMConnection(let config): return .imTest(try await engine.testIMConnection(config))

            case .mcpSession(let botId, let cwds):
                return .mcpSession(mcpSession(botId: botId, cwds: cwds))
            case .mcpCall(let botId, let tool, let arguments):
                return .text(try await callTool(botId: botId, tool: tool, arguments: arguments))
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
    /// 识别调用方 Bot 并给出工具清单与说明
    private func mcpSession(botId: String?, cwds: [String]) -> MCPSession? {
        guard let caller = engine.resolveCaller(botId: botId, cwds: cwds) else { return nil }
        let toolbox = MCPToolbox(
            caller: caller,
            dispatcher: engine.dispatcher,
            agentIds: engine.agents.map(\.id),
            artifactBaseURL: artifactLocalBaseURL
        ) { _ in "" }
        return MCPSession(caller: caller, instructions: toolbox.instructions, tools: toolbox.listingJSON)
    }

    /// 起本机 MCP 入口：成功后 Bot 工作区改按 HTTP 注入 lulubot 工具；端口被占或令牌写不了时保持每个会话一个 stdio 进程
    private func startMCPListener() {
        guard let mcpPort else { return }
        do {
            let token = try MCPHTTPAccess.loadOrCreateToken(in: engine.store.rootURL)
            let listener = try MCPHTTPHandler.bind(port: mcpPort, token: token) { [weak self] botId, body in
                await self?.respondMCP(botId: botId, body: body)
            }
            mcpListener = listener
            guard let port = listener.localAddress?.port else { return }
            engine.dispatcher.helpers.mcpHTTP = MCPHTTPAccess(port: port, token: token)
        } catch {
            print("本机 MCP 入口启动失败，改用每个会话一个 lulubot-mcp：\(error.localizedDescription)")
        }
    }

    private func respondMCP(botId: String, body: Data) async -> Data? {
        guard let session = mcpSession(botId: botId, cwds: []) else { return nil }
        let mcp = MCPProtocol(name: "lulubot", instructions: session.instructions, toolsJSON: session.tools) { [weak self] name, arguments in
            guard let self else { throw ToolError("lulubot-server 正在退出") }
            return try await self.callTool(botId: session.caller.id, tool: name, arguments: arguments)
        }
        return await mcp.respond(to: body)
    }

    private func callTool(botId: String, tool: String, arguments: String) async throws -> String {
        guard let caller = engine.bots.first(where: { $0.id == botId }) else { throw ToolError("找不到 Bot：\(botId)") }
        let dispatcher = engine.dispatcher
        let agentIds = engine.agents.map(\.id)
        let artifactBaseURL = artifactLocalBaseURL
        let invokeMac: @Sendable (SystemActionRequest) async throws -> String = { [weak self] request in
            guard let self else { throw ToolError("lulubot-server 正在退出") }
            return try await self.invokeMac(request)
        }
        return try await Task.detached {
            try await MCPToolbox(
                caller: caller,
                dispatcher: dispatcher,
                agentIds: agentIds,
                artifactBaseURL: artifactBaseURL,
                invokeMac: invokeMac
            )
                .call(tool, arguments: arguments)
        }.value
    }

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
