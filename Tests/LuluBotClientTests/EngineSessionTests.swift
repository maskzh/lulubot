import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("连接会话的共用操作")
struct EngineSessionTests {
    private func target(_ bot: Bot) -> ChatTarget {
        ChatTarget(bot: bot, thread: BotThread(id: bot.id, botId: bot.id, title: bot.name, kind: .default))
    }

    @Test("草稿为空时发送只提示，不进入发送中")
    func submitEmptyDraftShowsToast() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-none.sock"), kind: .mobile))
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        await session.submitDraft(to: target(bot))
        #expect(session.toast == L("请输入指令或附加内容", "Enter a message or attach content"))
        #expect(session.sendingConversationIds.isEmpty)
    }

    @Test("远程会话主动重连时先切为连接中，连不上时明确回报断开而不卡死转圈")
    func remoteReconnectTransitionsToConnectingThenDisconnected() async throws {
        // 指向不可达的本地端口：启动后立刻失败，主动 reconnect 应先置 nil 并在失败后回到 false
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .mobile)
        let session = EngineSession(client: client)
        session.start()
        defer { client.stop() }
        session.reconnect()
        #expect(session.remoteConnected == nil)
        // 并行全量测试时主线程会先排队执行其他 UI 布局测试，等待上限留足余量
        let deadline = ContinuousClock.now + .seconds(10)
        while session.remoteConnected != false, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(session.remoteConnected == false)
    }

    @Test("pause 后即使 remoteConnected 仍保留 true，isConnectionReady 也必须为 false，防止提前消费分享队列")
    func pauseMakesConnectionNotReadyDespiteStaleRemoteFlag() async throws {
        // 模拟远端连接：pause 后 client.isReady == false，isConnectionReady 必须为 false
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .mobile)
        let session = EngineSession(client: client)
        session.start()
        defer { client.stop() }
        client.pause()
        #expect(!client.isReady)
        #expect(!session.isConnectionReady)
    }

    @Test("草稿发送遇到连接断开时返回 false、保留草稿内容且不残留发送中状态")
    func submitDraftPreservesDraftOnDisconnect() async {
        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-disconnect-\(UUID().uuidString).sock"), kind: .mobile)
        let session = EngineSession(client: client)
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        session.drafts.setPlainText("分享的消息", for: bot.id)
        session.start()

        let task = Task { await session.submitDraft(to: target(bot)) }
        try? await Task.sleep(for: .milliseconds(50))
        client.stop()
        let sent = await task.value

        #expect(!sent)
        #expect(session.sendingConversationIds.isEmpty)
        #expect(session.drafts.draft(for: bot.id).segments.plainText == "分享的消息")
        #expect(session.toast?.isEmpty == false)
    }

    @Test("只读项目话题发送时保留草稿、跳过上传并提示")
    func submitDraftOnReadOnlyProjectKeepsDraft() async {
        let session = EngineSession(client: EngineClient(endpoint: .unix(path: "/tmp/lulubot-none.sock"), kind: .mobile))
        let lead = Bot(id: "lead", name: "Lead", agentId: "codex", workspacePath: "/tmp/lead", isLead: true)
        let project = Project(id: "prj-1", name: "项目", leadBotId: lead.id, status: .archived)
        let thread = BotThread(id: "t-1", botId: lead.id, projectId: project.id, title: "话题", kind: .user)
        session.mirror.apply(.bots([lead]))
        session.mirror.apply(.projects([project]))
        session.mirror.apply(.threads(ThreadDelta(upserted: [thread], removedIds: [])))
        session.drafts.setPlainText("保留的草稿", for: thread.id)

        let sent = await session.submitDraft(to: ChatTarget(bot: lead, thread: thread))
        #expect(!sent)
        #expect(session.drafts.draft(for: thread.id).segments.plainText == "保留的草稿")
        #expect(session.sendingConversationIds.isEmpty)
        #expect(session.toast == L("会话已只读或已关闭，无法发送", "This session is read-only or closed"))
    }

    @Test("旧缓存缺少 isRexInstalled 等能力字段时，仍用缓存秒开界面，但不设 resume 游标以触发连接后全量快照补齐")
    func legacyCacheSkipsDeltaResumeUntilCapabilitiesAreComplete() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lulubot-legacy-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = SnapshotCache(directory: dir)
        let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-legacy-\(UUID().uuidString).sock")
        let bot = Bot(id: "b1", name: "B1", agentId: "codex", workspacePath: "/tmp/b1")
        let cursor = EventCursor(epoch: "epoch-1", seq: 12)

        // 1. 旧缓存缺少 isRexInstalled：应先恢复 Bot 列表供秒开，但 client.eventCursor 保持 nil（避免 delta resume 永远漏同步）
        let thread = BotThread(id: bot.id, botId: bot.id, title: bot.name, kind: .default)
        let legacySnapshot = EngineSnapshot(
            bots: [bot], agents: [], threads: [thread], tasks: [],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            installedAgentIds: [], readCursors: [:], isRexInstalled: nil
        )
        cache.save(.init(snapshot: legacySnapshot, cursor: cursor), for: endpoint)

        let legacyClient = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        let legacySession = EngineSession(client: legacyClient, cache: cache)
        legacySession.start()
        defer { legacyClient.stop() }
        #expect(legacySession.mirror.hasLoadedSnapshot)
        #expect(legacySession.mirror.bots.map(\.id) == [bot.id])
        #expect(legacyClient.eventCursor == nil)

        // 2. 完整缓存包含全部能力字段：正常设置 resume 游标走增量补发
        let completeSnapshot = EngineSnapshot(
            bots: [bot], agents: [], threads: [thread], tasks: [],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            installedAgentIds: ["codex"], readCursors: [:], isRexInstalled: true, botModels: [bot.id: "gpt-5.4"],
            botUsages: [bot.id: BotUsage(contextUsedPercent: 32, fiveHourUsedPercent: 18)],
            homeDirectory: "/Users/server",
            speechRecognitionAvailable: true,
            artifacts: []
        )
        cache.save(.init(snapshot: completeSnapshot, cursor: cursor), for: endpoint)

        let completeClient = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
        let completeSession = EngineSession(client: completeClient, cache: cache)
        completeSession.start()
        defer { completeClient.stop() }
        #expect(completeSession.mirror.isRexInstalled == true)
        #expect(completeSession.mirror.botModels[bot.id] == "gpt-5.4")
        #expect(completeSession.mirror.botUsages[bot.id]?.contextUsedPercent == 32)
        #expect(completeSession.mirror.botUsages[bot.id]?.fiveHourUsedPercent == 18)
        #expect(completeSession.mirror.speechRecognitionAvailable == true)
        #expect(completeClient.eventCursor == cursor)
    }

    @Test("EngineMirror 同步 botModels 增量事件并去重，且支持快照往返")
    func mirrorSyncsBotModels() {
        let mirror = EngineMirror()
        #expect(mirror.botModels.isEmpty)
        #expect(mirror.apply(.botModels(["b1": "claude-opus-4-6"])))
        #expect(!mirror.apply(.botModels(["b1": "claude-opus-4-6"])))
        #expect(mirror.botModels["b1"] == "claude-opus-4-6")

        let restored = EngineMirror()
        for event in mirror.snapshot().events { restored.apply(event) }
        #expect(restored.botModels["b1"] == "claude-opus-4-6")

        #expect(mirror.apply(.botModels([:])))
        #expect(mirror.botModels["b1"] == nil)
    }

    @Test("iOS 收到 rexInstalled 事件后实时解析 Rex 入口：true 返回 .rex，false 返回 nil")
    func iOSTerminalEntryReactsToRexInstalledEvent() {
        let mirror = EngineMirror()
        #expect(mirror.sessionTerminalEntry(platform: .iOS) == nil)
        #expect(mirror.apply(.rexInstalled(true)))
        #expect(mirror.sessionTerminalEntry(platform: .iOS) == .rex)
        #expect(mirror.apply(.rexInstalled(false)))
        #expect(mirror.sessionTerminalEntry(platform: .iOS) == nil)
    }

    @Test("startNewThread 在当前已是空非主会话时直接停留，不发起新建请求")
    func startNewThreadStaysOnEmptyNonDefaultThread() async {
        let client = EngineClient(endpoint: .webSocket(host: "127.0.0.1", port: 1), kind: .mobile)
        let session = EngineSession(client: client)
        defer { client.stop() }
        let bot = Bot(id: "a", name: "A", agentId: "codex", workspacePath: "/tmp/a")
        session.mirror.apply(.bots([bot]))
        session.mirror.apply(.threads(ThreadDelta(
            upserted: [
                BotThread(id: bot.id, botId: bot.id, title: bot.name, kind: .default),
                BotThread(id: "a-empty", botId: bot.id, title: "新话题", kind: .user)
            ],
            removedIds: []
        )))

        let targetThreadId = await session.startNewThread(botId: bot.id, fromThreadId: "a-empty")
        #expect(targetThreadId == "a-empty")
        #expect(session.toast == nil)
    }
}

@MainActor
@Suite("语音识别的共用入口")
struct EngineSessionVoiceTests {
    @Test("未连接时立即提示、草稿不变，且不残留识别中状态（不会卡在识别中）")
    func transcribeFailureKeepsDraft() async {
        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-voice-\(UUID().uuidString).sock"), kind: .mobile)
        let session = EngineSession(client: client)
        session.start()
        defer { client.stop() }
        session.drafts.setPlainText("原有内容", for: "a")
        let appended = await session.transcribeVoice(WAVAudio.wav(pcm16: Data(count: 32)), into: "a")
        #expect(!appended)
        #expect(session.toast != nil)
        #expect(session.drafts.draft(for: "a").segments == [.text("原有内容")])
        #expect(session.transcribingConversationIds.isEmpty)
    }

    @Test("语音识别可用性随事件与快照同步，未上报或未配置时不能长按说话")
    func speechRecognitionAvailabilityGatesVoiceInput() {
        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-voice-\(UUID().uuidString).sock"), kind: .mobile)
        let session = EngineSession(client: client)
        defer { client.stop() }
        #expect(!session.canTranscribeVoice)

        #expect(session.mirror.apply(.speechRecognitionAvailable(true)))
        #expect(session.canTranscribeVoice)

        let restored = EngineMirror()
        for event in session.mirror.snapshot().events { restored.apply(event) }
        #expect(restored.speechRecognitionAvailable == true)

        #expect(session.mirror.apply(.speechRecognitionAvailable(false)))
        #expect(!session.canTranscribeVoice)
    }

    @Test("握手快照后同批次紧跟的 speechRecognitionAvailable(true) 事件不被陈旧快照覆盖")
    func eventImmediatelyAfterSnapshotIsNotClobbered() async {
        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-order-\(UUID().uuidString).sock"), serverURL: nil, kind: .app)
        let session = EngineSession(client: client)
        client.onSnapshot = { snapshot in
            for event in snapshot.events { _ = session.mirror.apply(event) }
            session.mirror.hasLoadedSnapshot = true
        }
        client.onEvent = { event in
            _ = session.mirror.apply(event)
        }
        defer { client.stop() }

        // 模拟握手 hello 完成，进入 finishHandshake 发出 .snapshot（请求 id = 1）
        client.handle(.reply(id: 0, .hello(protocolVersion: EngineProtocol.version, build: "test")))
        await Task.yield()

        // 模拟同一批 socket 读入：先收到 speechRecognitionAvailable=false 的快照应答，紧接着同轮收到 seq+1 的 true 事件
        let staleSnapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            installedAgentIds: [], readCursors: [:], isRexInstalled: true,
            botModels: [:], botUsages: [:], homeDirectory: "/Users/test",
            speechRecognitionAvailable: false
        )
        client.handle(.reply(id: 1, .snapshot(staleSnapshot, cursor: EventCursor(epoch: "e1", seq: 16))))
        client.handle(.event(.speechRecognitionAvailable(true), seq: 17))
        await Task.yield()

        #expect(session.mirror.speechRecognitionAvailable == true)
        #expect(session.canTranscribeVoice)
        #expect(client.eventCursor == EventCursor(epoch: "e1", seq: 17))
    }

    /// 构造已完成握手（`isReady == true`）而不建立真实连接的会话，用于拦截存在感请求
    private func makeReadySession() async -> (session: EngineSession, client: EngineClient) {
        let client = EngineClient(
            endpoint: .unix(path: "/tmp/lulubot-presence-\(UUID().uuidString).sock"),
            serverURL: nil,
            kind: .mobile
        )
        let session = EngineSession(client: client)
        client.handle(.reply(id: 0, .hello(protocolVersion: EngineProtocol.version, build: "test")))
        await Task.yield()
        await Task.yield()
        let snapshot = EngineSnapshot(
            bots: [], agents: [], threads: [], tasks: [],
            surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
            threadActivities: [:], subagentsByThread: [:],
            imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
            installedAgentIds: [], readCursors: [:], isRexInstalled: false,
            botModels: [:], botUsages: [:], homeDirectory: "/tmp",
            speechRecognitionAvailable: false
        )
        client.handle(.reply(id: 1, .snapshot(snapshot, cursor: EventCursor(epoch: "e1", seq: 1))))
        let deadline = ContinuousClock.now + .seconds(2)
        while !client.isReady, ContinuousClock.now < deadline {
            await Task.yield()
        }
        return (session, client)
    }

    @Test("存在感上报按序串行并收敛到最新状态，不被旧请求乱序覆盖")
    func presenceUpdatesConvergeToLatestState() async throws {
        let (session, client) = await makeReadySession()
        defer { client.stop() }
        var received: [ClientPresencePayload] = []
        session.requestInterceptor = { request in
            guard case .updateClientPresence(let platform, let isActive, let focused) = request else { return .ok }
            if focused == "thread-a" { try? await Task.sleep(for: .milliseconds(80)) }
            received.append(ClientPresencePayload(
                platform: platform,
                isActive: isActive,
                focusedConversationId: focused
            ))
            return .ok
        }

        session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: true,
            focusedConversationId: "thread-a"
        ))
        // 等首个请求进入拦截器（已在途）后再连续切换，验证不会被旧请求乱序覆盖
        try? await Task.sleep(for: .milliseconds(10))
        session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: true,
            focusedConversationId: "thread-b"
        ))
        session.updatePresence(ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: false,
            focusedConversationId: "thread-b"
        ))

        let deadline = ContinuousClock.now + .seconds(2)
        while received.last?.isActive != false, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(120))
        #expect(received.first?.isActive == true)
        #expect(received.last?.isActive == false)
        #expect(received.last?.focusedConversationId == nil)
    }

    @Test("存在感上报失败后回退去重记录，后续更新可重新上报")
    func presenceFailureAllowsRetry() async throws {
        let (session, client) = await makeReadySession()
        defer { client.stop() }
        var attempts = 0
        session.requestInterceptor = { request in
            guard case .updateClientPresence = request else { return .ok }
            attempts += 1
            if attempts == 1 { throw EngineClient.ClientError.disconnected }
            return .ok
        }

        let presence = ClientPresencePayload(
            platform: ClientPresencePayload.macOSPlatform,
            isActive: true,
            focusedConversationId: "thread-x"
        )
        session.updatePresence(presence)
        let deadline = ContinuousClock.now + .seconds(2)
        while attempts < 1, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try? await Task.sleep(for: .milliseconds(30))
        session.updatePresence(presence)
        while attempts < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(attempts == 2)
    }
}
