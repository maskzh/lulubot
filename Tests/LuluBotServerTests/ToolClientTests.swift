import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

@MainActor
@Suite("lulubot-mcp 与钩子经 server 执行")
struct ToolClientTests {
    private let helpers = LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")

    /// 临时数据目录 + 一个 Bot + 已启动的 server（unix socket 路径有长度上限，放在 /tmp 下）
    private func makeServer() throws -> (EngineServer, Bot, () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        try server.start()
        return (server, bot, {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
        })
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("按工作目录识别调用方并以其身份 reply：任务完成并推给 App，工具类客户端收不到事件")
    func mcpReplyCompletesTask() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        let store = server.engine.store
        let task = try store.writeTask(for: bot, prompt: "看一下发布")
        _ = try store.updateTask(id: task.id) { $0.status = .running }
        server.engine.storeDidChange()

        var appTasks: [DispatchTask] = []
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onSnapshot = { appTasks = $0.tasks }
        app.onEvent = {
            switch $0 {
            case .tasks(let tasks): appTasks = tasks
            case .tasksChanged(let delta): appTasks = delta.applied(to: appTasks)
            default: break
            }
        }
        app.start()
        var toolEvents = 0
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.onEvent = { _ in toolEvents += 1 }
        tool.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        #expect(await tool.waitUntilReady(timeout: .seconds(3)))

        let reply = try await tool.request(.mcpSession(botId: nil, cwds: ["/elsewhere", bot.workspacePath + "/sub"], sessionKey: nil))
        guard case .mcpSession(let session?) = reply else {
            Issue.record("未识别出调用方：\(reply)")
            return
        }
        #expect(session.caller.id == bot.id)
        #expect(session.tools.contains(#""name":"reply""#))

        let result = try await tool.request(.mcpCall(botId: bot.id, sessionKey: nil, tool: "reply", arguments: #"{"task_id":"\#(task.id)","text":"已发布"}"#))
        guard case .text = result else {
            Issue.record("工具没有返回文本：\(result)")
            return
        }
        try await waitUntil { appTasks.contains { $0.id == task.id && $0.status == .completed } }
        #expect(appTasks.contains { $0.id == task.id && $0.status == .completed })
        #expect(toolEvents == 0)

        // 定时任务后台会话（stdio 进程带上自己的会话标识）：按白名单开放，交互卡片等被拦下
        let sched = Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: "sched-poll-0001")
        let schedReply = try await tool.request(.mcpSession(botId: bot.id, cwds: [], sessionKey: sched))
        guard case .mcpSession(let schedSession?) = schedReply else {
            Issue.record("未识别出后台会话调用方：\(schedReply)")
            return
        }
        #expect(schedSession.tools.contains(#""name":"reply""#))
        #expect(!schedSession.tools.contains(#""name":"render""#))
        await #expect(throws: (any Error).self) {
            try await tool.request(.mcpCall(botId: bot.id, sessionKey: sched, tool: "render", arguments: "{}"))
        }
    }

    @Test("Mac 系统能力转给在线的 App 执行；没有 App 在线时立即报错")
    func macInvokeRoutesToApp() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await tool.waitUntilReady(timeout: .seconds(3)))

        await #expect(throws: EngineClient.ClientError.self) {
            try await tool.request(.mcpCall(botId: bot.id, sessionKey: nil, tool: "clipboard_read", arguments: "{}"))
        }

        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        var invoked: [SystemActionRequest] = []
        app.onInvoke = { request in
            invoked.append(request)
            return SystemActionResponse(id: request.id, ok: true, output: "剪贴板内容")
        }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))

        let result = try await tool.request(.mcpCall(botId: bot.id, sessionKey: nil, tool: "clipboard_read", arguments: "{}"))
        guard case .text(let text) = result else {
            Issue.record("工具没有返回文本：\(result)")
            return
        }
        #expect(text == "剪贴板内容")
        #expect(invoked.map(\.action) == ["clipboard_read"])
        #expect(invoked.first?.botId == bot.id)
    }

    @Test("手机端「用 Rex 打开」（Bot 或子 Agent）经 server 转给在线的 Mac App 执行")
    func openInRexForwardsToMacApp() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        var invoked: [SystemActionRequest] = []
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onInvoke = { request in
            invoked.append(request)
            return SystemActionResponse(id: request.id, ok: true, output: "")
        }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        let phone = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        phone.start()
        #expect(await phone.waitUntilReady(timeout: .seconds(3)))

        try await phone.request(.openInRex(bot, subagentName: nil))
        try await phone.request(.openInRex(bot, subagentName: "worker"))
        #expect(invoked.map(\.action) == [SystemActionRequest.openInRexAction, SystemActionRequest.openInRexAction])
        #expect(invoked.map(\.botId) == [bot.id, bot.id])
        #expect(invoked.map { $0.arguments[SystemActionRequest.subagentArgument] } == [nil, "worker"])
    }

    @Test("BotEngine 快照透传宿主机 Rex 安装状态且保持当前协议版本")
    func snapshotPropagatesRexAvailability() throws {
        #expect(EngineProtocol.version == 9)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-rex-engine-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = BotStore(rootURL: dir)

        let engineWithRex = BotEngine(store: store, rexInstalledDetector: { true })
        #expect(engineWithRex.snapshot.isRexInstalled == true)

        let engineWithoutRex = BotEngine(store: store, rexInstalledDetector: { false })
        #expect(engineWithoutRex.snapshot.isRexInstalled == false)
    }

    @Test("服务端增量续传与重连主动刷新并补发宿主机最新 Rex 安装状态")
    func serverRefreshesAndSyncsRexAvailabilityOnResumeAndSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-rex-resume-\(UUID().uuidString.prefix(8)).sock")
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        _ = try dispatcher.createBot(name: "Ops", summary: nil, agentId: "codex", instructions: nil)

        // 可切换的宿主机 Rex 状态（模拟服务端不重启时用户新装/卸载 Rex）
        final class MutableFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Bool
            init(_ initial: Bool) { value = initial }
            func get() -> Bool { lock.withLock { value } }
            func set(_ next: Bool) { lock.withLock { value = next } }
        }
        let hostRex = MutableFlag(true)
        let engine = BotEngine(store: store, dispatcher: dispatcher, rexInstalledDetector: { hostRex.get() })
        let server = EngineServer(engine: engine, socketURL: socketURL, build: "test")
        try server.start()
        defer {
            server.engine.stop()
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
        }

        // 先用首个客户端拿当前有效 cursor
        let first = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        first.start()
        #expect(await first.waitUntilReady(timeout: .seconds(3)))
        let cursor = try #require(first.eventCursor)
        first.stop()

        // 1. 宿主机状态未变化（cursor 之后无新事件）时走 delta resume，仍应补发 .rexInstalled(true)
        var resumedRexEvents: [Bool] = []
        let resumedClient = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        resumedClient.onEvent = { event in
            if case .rexInstalled(let installed) = event { resumedRexEvents.append(installed) }
        }
        resumedClient.resume(from: cursor)
        resumedClient.start()
        #expect(await resumedClient.waitUntilReady(timeout: .seconds(3)))
        #expect(resumedRexEvents.last == true)
        #expect(resumedClient.eventCursor == cursor)
        resumedClient.stop()

        // 2. 服务端不重启，宿主机卸载 Rex 后新连接拉快照 & 续传均应立即拿到 false
        hostRex.set(false)
        var snapshotRex: Bool?
        let freshClient = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        freshClient.onSnapshot = { snapshotRex = $0.isRexInstalled }
        freshClient.start()
        #expect(await freshClient.waitUntilReady(timeout: .seconds(3)))
        #expect(snapshotRex == false)
        freshClient.stop()

        // 3. 宿主机重新安装 Rex，客户端用旧 cursor 续传应立刻收到 true
        hostRex.set(true)
        var reinstalledEvents: [Bool] = []
        let rejoinClient = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        rejoinClient.onEvent = { event in
            if case .rexInstalled(let installed) = event { reinstalledEvents.append(installed) }
        }
        rejoinClient.resume(from: cursor)
        rejoinClient.start()
        #expect(await rejoinClient.waitUntilReady(timeout: .seconds(3)))
        #expect(reinstalledEvents.last == true)
        rejoinClient.stop()
    }

    @Test("移动端：拉快照、收事件，但不承接 Mac 系统能力（只有移动端在线时立即报错）")
    func mobileSubscribesWithoutMacInvoke() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        var snapshotBots: [Bot] = []
        var invoked = 0
        let mobile = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .mobile)
        mobile.onSnapshot = { snapshotBots = $0.bots }
        mobile.onInvoke = { request in
            invoked += 1
            return SystemActionResponse(id: request.id, ok: true, output: "")
        }
        mobile.start()
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await mobile.waitUntilReady(timeout: .seconds(3)))
        #expect(await tool.waitUntilReady(timeout: .seconds(3)))
        #expect(snapshotBots.contains { $0.id == bot.id })

        await #expect(throws: EngineClient.ClientError.self) {
            try await tool.request(.mcpCall(botId: bot.id, sessionKey: nil, tool: "clipboard_read", arguments: "{}"))
        }
        #expect(invoked == 0)
    }

    @Test("钩子上报经 server 推进 Bot 的实时过程并推给 App")
    func hookUpdatesActivity() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        var activities: [String: BotActivity] = [:]
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onEvent = { if case .botActivities(let latest) = $0 { activities = latest } }
        app.start()
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))

        let payload = Data(#"{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/repo/App.swift"}}"#.utf8)
        try await tool.request(.hook(botId: bot.id, sessionKey: nil, payload: payload))

        try await waitUntil { activities[bot.id] != nil }
        #expect(activities[bot.id]?.step == 1)
    }

    @Test("Hook 模型同步：仅主会话更新并广播，定时/群/子代理不覆盖，重置/切 Agent/删除均清理且协议保持 v7")
    func hookModelUpdatesAndLifecycleCleanup() async throws {
        #expect(EngineProtocol.version == 9)
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }

        var observedModels: [String: String] = [:]
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onSnapshot = { observedModels = $0.botModels ?? [:] }
        app.onEvent = { if case .botModels(let latest) = $0 { observedModels = latest } }
        app.start()
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))
        #expect(await tool.waitUntilReady(timeout: .seconds(3)))
        #expect(observedModels.isEmpty)

        // 1. 主会话 Hook 上报模型名（model 字段）→ 写入引擎快照并广播给客户端
        let mainPayload = Data(#"{"hook_event_name":"SessionStart","model":"gpt-5.4"}"#.utf8)
        try await tool.request(.hook(botId: bot.id, sessionKey: bot.herdrSessionName, payload: mainPayload))
        try await waitUntil { observedModels[bot.id] == "gpt-5.4" }
        #expect(server.engine.botModels[bot.id] == "gpt-5.4")
        #expect(server.engine.snapshot.botModels?[bot.id] == "gpt-5.4")

        // 2. 定时任务后台会话（-sched-…）、群会话（-g...）、子代理（sub-...）均不得覆盖主会话模型
        let schedPayload = Data(#"{"hook_event_name":"SessionStart","model":"sched-model"}"#.utf8)
        try await tool.request(.hook(botId: bot.id, sessionKey: Bot.scheduleSessionName(base: bot.herdrSessionName, scheduleId: "sched-poll-0001"), payload: schedPayload))
        let groupPayload = Data(#"{"hook_event_name":"PreToolUse","model":"group-model"}"#.utf8)
        try await tool.request(.hook(botId: bot.id, sessionKey: Bot.groupSessionName(base: bot.herdrSessionName, groupId: "grp123456"), payload: groupPayload))
        let subagentPayload = Data(#"{"hook_event_name":"PreToolUse","model":"subagent-model"}"#.utf8)
        try await tool.request(.hook(botId: bot.id, sessionKey: "sub-fix-a1b2", payload: subagentPayload))
        #expect(server.engine.botModels[bot.id] == "gpt-5.4")

        // 3. 空模型载荷不覆盖已有模型；agy modelName 可更新主会话模型
        try await tool.request(.hook(botId: bot.id, sessionKey: nil, payload: Data(#"{"hook_event_name":"Stop","model":"  "}"#.utf8)))
        #expect(server.engine.botModels[bot.id] == "gpt-5.4")
        try await tool.request(.hook(botId: bot.id, sessionKey: nil, payload: Data(#"{"hookEventName":"PreToolUse","modelName":"gemini-3-pro"}"#.utf8)))
        try await waitUntil { observedModels[bot.id] == "gemini-3-pro" }
        #expect(server.engine.botModels[bot.id] == "gemini-3-pro")

        // 4. 开启新话题（resetBotContext）清理旧模型
        server.engine.resetBotContext(bot)
        try await waitUntil { observedModels[bot.id] == nil }
        #expect(server.engine.botModels[bot.id] == nil)

        // 5. 切换 Agent（switchBotAgent）清理旧模型，避免切 Agent 后残留旧模型名
        try await tool.request(.hook(botId: bot.id, sessionKey: bot.herdrSessionName, payload: Data(#"{"model":"gpt-5.4"}"#.utf8)))
        try await waitUntil { observedModels[bot.id] == "gpt-5.4" }
        server.engine.switchBotAgent(bot, to: .claudeCode)
        try await waitUntil { observedModels[bot.id] == nil }
        #expect(server.engine.botModels[bot.id] == nil)

        // 6. 删除非 Lead Bot 清理旧模型
        let second = try server.engine.createBot(agent: .claudeCode)
        try await tool.request(.hook(botId: second.id, sessionKey: second.herdrSessionName, payload: Data(#"{"model":"claude-opus-4-6"}"#.utf8)))
        try await waitUntil { observedModels[second.id] == "claude-opus-4-6" }
        server.engine.deleteBot(second)
        try await waitUntil { observedModels[second.id] == nil }
        #expect(server.engine.botModels[second.id] == nil)
    }

    @Test("blocking 卡片：工具调用挂起期间卡片已推给 App，App 作答后调用返回")
    func blockingCardReachesAppBeforeReturn() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        var surfaces: [BotSurface] = []
        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        app.onEvent = { if case .surfaces(let latest) = $0 { surfaces = latest } }
        app.start()
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))

        let arguments = #"{"mode":"blocking","title":"发布确认","components":[{"id":"root","component":"Text","text":"确认发布？"}]}"#
        let call = Task { try await tool.request(.mcpCall(botId: bot.id, sessionKey: nil, tool: "render", arguments: arguments)) }
        try await waitUntil { surfaces.contains { $0.status == .active } }
        let surface = try #require(surfaces.first { $0.status == .active })

        try await app.request(.submitSurfaceAction(surface, actionName: "confirm", context: nil, data: nil))
        guard case .text(let text) = try await call.value else {
            Issue.record("工具没有返回文本")
            return
        }
        #expect(text.contains("confirm"))
    }

    @Test("subagent_start 的 agent 只列本机已安装的 Agent 并带名称；都没装时不给枚举")
    func subagentStartAgentEnumListsInstalledOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dispatcher = BotDispatcher(
            store: BotStore(rootURL: root),
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = Bot(name: "Ops", agentId: "shell-coder", workspacePath: root.appendingPathComponent("ws").path)
        let installed = ExternalAgent(id: "shell-coder", name: "Shell Coder", command: ["/bin/sh"], integration: .claudeCode)
        let missing = ExternalAgent(id: "ghost-coder", name: "Ghost Coder", command: ["/nonexistent/ghost-coder"], integration: .codex)

        let toolbox = MCPToolbox(caller: bot, dispatcher: dispatcher, agents: [installed, missing], invokeMac: { _ in "" })
        let agentProperty = try #require(toolbox.tools.first { $0.name == "subagent_start" }?.properties["agent"])
        #expect(agentProperty["enum"] as? [String] == ["shell-coder"])
        let description = agentProperty["description"] as? String ?? ""
        #expect(description.contains("shell-coder（Shell Coder）"))
        #expect(!description.contains("ghost-coder"))

        let noneInstalled = MCPToolbox(caller: bot, dispatcher: dispatcher, agents: [missing], invokeMac: { _ in "" })
        let emptyProperty = try #require(noneInstalled.tools.first { $0.name == "subagent_start" }?.properties["agent"])
        #expect(emptyProperty["enum"] == nil)
    }

    @Test("MCPToolbox 提示词与 post 工具描述包含开工先 post、补充同步与群聊/Bot 约束")
    func mcpToolboxPostPromptGuidance() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = BotStore(rootURL: root)
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: helpers
        )
        let bot = Bot(name: "Ops", agentId: "codex", workspacePath: root.appendingPathComponent("ws").path)
        let toolbox = MCPToolbox(caller: bot, dispatcher: dispatcher, agents: [ExternalAgent(id: "codex", name: "Codex", command: ["codex"], integration: .codex)], invokeMac: { _ in "" })

        #expect(toolbox.instructions.contains("你是 Lulu Bot 中的 Bot「Ops」。用户单聊开工前和阶段进展用 post 同步，最终结论用 reply 回传"))
        let postTool = try #require(toolbox.tools.first { $0.name == "post" })
        #expect(postTool.description.contains("用户单聊开工前先简短说明打算怎么做"))
        #expect(postTool.description.contains("有阶段进展或收到「补充」时同步"))
        #expect(postTool.description.contains("群聊和其他 Bot 请求不要调"))
    }
}
