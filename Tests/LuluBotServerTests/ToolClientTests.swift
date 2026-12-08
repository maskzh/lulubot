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
        let task = try store.writeInboxBundle(for: bot, prompt: "看一下发布", context: ContextEnvelope())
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

        let reply = try await tool.request(.mcpSession(botId: nil, cwds: ["/elsewhere", bot.workspacePath + "/sub"]))
        guard case .mcpSession(let session?) = reply else {
            Issue.record("未识别出调用方：\(reply)")
            return
        }
        #expect(session.caller.id == bot.id)
        #expect(session.tools.contains(#""name":"reply""#))

        let result = try await tool.request(.mcpCall(botId: bot.id, tool: "reply", arguments: #"{"task_id":"\#(task.id)","text":"已发布"}"#))
        guard case .text = result else {
            Issue.record("工具没有返回文本：\(result)")
            return
        }
        try await waitUntil { appTasks.contains { $0.id == task.id && $0.status == .completed } }
        #expect(appTasks.contains { $0.id == task.id && $0.status == .completed })
        #expect(toolEvents == 0)
    }

    @Test("Mac 系统能力转给在线的 App 执行；没有 App 在线时立即报错")
    func macInvokeRoutesToApp() async throws {
        let (server, bot, cleanup) = try makeServer()
        defer { cleanup() }
        let tool = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .tool)
        tool.start()
        #expect(await tool.waitUntilReady(timeout: .seconds(3)))

        await #expect(throws: EngineClient.ClientError.self) {
            try await tool.request(.mcpCall(botId: bot.id, tool: "clipboard_read", arguments: "{}"))
        }

        let app = EngineClient(socketURL: server.socketURL, serverURL: nil, kind: .app)
        var invoked: [SystemActionRequest] = []
        app.onInvoke = { request in
            invoked.append(request)
            return SystemActionResponse(id: request.id, ok: true, output: "剪贴板内容")
        }
        app.start()
        #expect(await app.waitUntilReady(timeout: .seconds(3)))

        let result = try await tool.request(.mcpCall(botId: bot.id, tool: "clipboard_read", arguments: "{}"))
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

    @Test("BotEngine 快照透传宿主机 Rex 安装状态且不递增协议版本")
    func snapshotPropagatesRexAvailabilityWithoutProtocolBump() throws {
        #expect(EngineProtocol.version == 5)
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
            try await tool.request(.mcpCall(botId: bot.id, tool: "clipboard_read", arguments: "{}"))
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
        let call = Task { try await tool.request(.mcpCall(botId: bot.id, tool: "render_card", arguments: arguments)) }
        try await waitUntil { surfaces.contains { $0.status == .active } }
        let surface = try #require(surfaces.first { $0.status == .active })

        try await app.request(.submitSurfaceAction(surface, actionName: "confirm", context: nil, data: nil))
        guard case .text(let text) = try await call.value else {
            Issue.record("工具没有返回文本")
            return
        }
        #expect(text.contains("confirm"))
    }
}
