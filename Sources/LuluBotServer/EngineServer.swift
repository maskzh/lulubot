import Foundation
import LuluBotCore
import LuluBotKit
import Network

/// 在本机 unix socket 上对外提供 `BotEngine`：处理请求、把引擎事件广播给 App 客户端，
/// 并把 Bot 调用的 Mac 系统能力转给最近连上的 App 执行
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
    private let build: String
    private let codec = FrameCodec()
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: FrameConnection] = [:]
    /// 已握手客户端的类型（只向 App 广播事件）
    private var clientKinds: [ObjectIdentifier: ClientKind] = [:]
    /// 在线的 App（Mac 系统能力提供者），最近连上的在最后
    private var macProviders: [ObjectIdentifier] = []
    /// 转给 App 执行、等待回传的 Mac 系统能力调用（请求 id → 提供者与等待方）
    private var pendingMacCalls: [String: (provider: ObjectIdentifier, continuation: CheckedContinuation<String, Error>)] = [:]

    public init(engine: BotEngine, socketURL: URL, build: String) {
        self.engine = engine
        self.socketURL = socketURL
        self.build = build
    }

    /// 开始监听并启动引擎（同一路径上已有 server 在运行时抛错）
    public func start() throws {
        let path = socketURL.path
        if Self.isServing(path: path) { throw ServerError.alreadyRunning(path) }
        try? FileManager.default.removeItem(at: socketURL)

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                // socket 文件在监听就绪时才创建，只允许当前用户连接
                chmod(path, 0o600)
            case .failed(let error):
                NSLog("lulubot-server 监听失败：%@", error.localizedDescription)
                exit(1)
            default:
                break
            }
        }
        listener.start(queue: .main)
        self.listener = listener

        engine.onEvent = { [weak self] event in self?.broadcast(.event(event)) }
        engine.start()
    }

    private func accept(_ connection: NWConnection) {
        let client = FrameConnection(connection: connection)
        let key = ObjectIdentifier(client)
        clients[key] = client
        client.start(
            onData: { [weak self, weak client] buffer in
                guard let self, let client else { return }
                for frame in self.codec.decodeLines(ClientFrame.self, from: &buffer) {
                    self.handle(frame, from: client)
                }
            },
            onClose: { [weak self] in self?.clientClosed(key) }
        )
    }

    private func clientClosed(_ key: ObjectIdentifier) {
        clients.removeValue(forKey: key)
        clientKinds.removeValue(forKey: key)
        macProviders.removeAll { $0 == key }
        for (id, call) in pendingMacCalls where call.provider == key {
            pendingMacCalls.removeValue(forKey: id)
            call.continuation.resume(throwing: ToolError("LuluBot 主应用已断开，请重试"))
        }
    }

    private func broadcast(_ frame: ServerFrame) {
        for (key, client) in clients where clientKinds[key] == .app { client.send(frame) }
    }

    private func handle(_ frame: ClientFrame, from client: FrameConnection) {
        let key = ObjectIdentifier(client)
        switch frame.request {
        case .hello(_, _, let kind):
            clientKinds[key] = kind
            if kind == .app {
                macProviders.removeAll { $0 == key }
                macProviders.append(key)
            }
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
            case .hello(let version, _, _):
                guard version == EngineProtocol.version else {
                    return .failure("协议版本不一致：server \(EngineProtocol.version)，客户端 \(version)")
                }
                return .hello(protocolVersion: EngineProtocol.version, build: build)
            case .snapshot: return .snapshot(engine.snapshot)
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

            case .arrangeRail(let order, let pinned): engine.arrangeRail(order, pinned: pinned)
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
                guard let caller = engine.resolveCaller(botId: botId, cwds: cwds) else { return .mcpSession(nil) }
                let toolbox = MCPToolbox(caller: caller, dispatcher: engine.dispatcher, agentIds: engine.agents.map(\.id)) { _ in "" }
                return .mcpSession(MCPSession(caller: caller, instructions: toolbox.instructions, tools: toolbox.listingJSON))
            case .mcpCall(let botId, let tool, let arguments):
                return .text(try await callTool(botId: botId, tool: tool, arguments: arguments))
            case .hook(let botId, let sessionKey, let payload):
                engine.handleHook(botId: botId, sessionKey: sessionKey, payload: payload)
            case .macResult:
                break
            }
            return .ok
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// 在后台以调用方身份执行 MCP 工具（工具里有同步的 herdr 调用与长时间等待，不能占住主线程）
    private func callTool(botId: String, tool: String, arguments: String) async throws -> String {
        guard let caller = engine.bots.first(where: { $0.id == botId }) else { throw ToolError("找不到 Bot：\(botId)") }
        let dispatcher = engine.dispatcher
        let agentIds = engine.agents.map(\.id)
        let invokeMac: @Sendable (SystemActionRequest) async throws -> String = { [weak self] request in
            guard let self else { throw ToolError("lulubot-server 正在退出") }
            return try await self.invokeMac(request)
        }
        return try await Task.detached {
            try await MCPToolbox(caller: caller, dispatcher: dispatcher, agentIds: agentIds, invokeMac: invokeMac)
                .call(tool, arguments: arguments)
        }.value
    }

    /// 把 Mac 系统能力调用转给最近连上的 App 执行并等待结果
    func invokeMac(_ request: SystemActionRequest) async throws -> String {
        guard let provider = macProviders.last, let client = clients[provider] else {
            throw ToolError("LuluBot 主应用未连接，无法使用 Mac 系统能力，请确认 LuluBot 已打开")
        }
        return try await withCheckedThrowingContinuation { continuation in
            pendingMacCalls[request.id] = (provider, continuation)
            client.send(ServerFrame.invoke(request))
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.macInvokeTimeout)
                self?.pendingMacCalls.removeValue(forKey: request.id)?
                    .continuation.resume(throwing: ToolError("LuluBot 主应用未响应，请确认 LuluBot 已打开并在菜单栏运行"))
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
