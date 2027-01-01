import Foundation
import Testing
import LuluBotCore
import LuluBotClient
@testable import LuluBotKit

@MainActor
@Suite("Swift EngineClient ↔ Go lulubot server 跨语言端到端联调")
struct GoServerInteropTests {
    /// 构建 Go 服务端二进制的超时上限（秒）
    private static let buildTimeoutSeconds: TimeInterval = 60
    /// 等待 Go 服务端输出监听地址的超时上限
    private static let serverStartupTimeout: Duration = .seconds(10)
    /// 客户端就绪与事件轮询等待上限（并行全量测试时主线程会先排队执行其他 UI 布局测试）
    private static let waitTimeout: Duration = .seconds(10)
    /// 等待异步事件与进程退出的轮询间隔
    private static let pollInterval: Duration = .milliseconds(25)
    /// 跨语言时间比对允许的误差（整秒持久化字段容差）
    private static let dateToleranceSeconds: TimeInterval = 0.01

    /// 定位仓库根目录下的 `server/` 目录
    private static func serverSourceDirectory() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LuluBotClientTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("server", isDirectory: true)
    }

    /// 查找本机 `mise` 或 `go` 可执行文件（优先 `mise` 以锁定 `server/mise.toml` 的 Go 版本）
    private nonisolated static func locateGoBuildCommand() -> (executable: String, prefixArgs: [String])? {
        let fm = FileManager.default
        let miseCandidates = [
            "/opt/homebrew/bin/mise",
            "/usr/local/bin/mise",
            NSHomeDirectory() + "/.local/bin/mise"
        ]
        for path in miseCandidates where fm.isExecutableFile(atPath: path) {
            return (path, ["exec", "--", "go"])
        }
        let goCandidates = [
            NSHomeDirectory() + "/.local/share/mise/shims/go",
            "/opt/homebrew/bin/go",
            "/usr/local/bin/go",
            "/usr/bin/go"
        ]
        for path in goCandidates where fm.isExecutableFile(atPath: path) {
            return (path, [])
        }
        return nil
    }

    /// 在后台线程编译临时 Go `lulubot` 二进制文件，避免阻塞 `@MainActor` 影响并行 UI/WebView 测试
    private nonisolated static func buildGoBinary(outputURL: URL, serverDir: URL) async throws -> Bool {
        try await Task.detached(priority: .userInitiated) {
            guard let tool = locateGoBuildCommand() else { return false }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool.executable)
            process.arguments = tool.prefixArgs + ["build", "-o", outputURL.path, "./cmd/lulubot"]
            process.currentDirectoryURL = serverDir
            let stderrPipe = Pipe()
            process.standardOutput = Pipe()
            process.standardError = stderrPipe
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errText = String(decoding: stderrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                Issue.record("编译 Go lulubot server 失败（exit=\(process.terminationStatus)）：\(errText)")
                return false
            }
            return true
        }.value
    }

    /// 轮询等待条件满足
    private func waitUntil(timeout: Duration = GoServerInteropTests.waitTimeout, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: Self.pollInterval)
        }
        return condition()
    }

    /// 构造绕过本机 HTTP 代理的临时 URLSession（避免本机 Clash 代理拦截 127.0.0.1 请求）
    private static func makeDirectHTTPSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }

    /// 线程安全的输出收集器，用于实时解析 Go 服务端启动后的 WebSocket 端口
    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""

        func append(_ data: Data) {
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.withLock { text.append(chunk) }
        }

        func snapshot() -> String {
            lock.withLock { text }
        }

        /// 解析 stdout 中的 `ws://127.0.0.1:<port>/v1` 端口号
        func parsedWebSocketPort() -> Int? {
            let current = snapshot()
            guard let range = current.range(of: "ws://127.0.0.1:") else { return nil }
            let rest = current[range.upperBound...]
            let digits = rest.prefix { $0.isNumber }
            return Int(digits)
        }
    }

    @Test("真实 Go lulubot server 与 Swift EngineClient 全链路互通（Unix Socket + WebSocket + 制品 HTTP）")
    func endToEndSwiftClientWithGoServer() async throws {
        let serverDir = Self.serverSourceDirectory()
        guard FileManager.default.fileExists(atPath: serverDir.appendingPathComponent("go.mod").path) else {
            return
        }

        // unix socket 路径受 sockaddr_un 104 字节上限约束，放在 /tmp 短路径下
        let homeURL = URL(fileURLWithPath: "/tmp/lb-go-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: homeURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: homeURL) }

        let binaryURL = homeURL.appendingPathComponent("lulubot")
        guard try await Self.buildGoBinary(outputURL: binaryURL, serverDir: serverDir) else {
            return
        }

        // 1. 直接写入整套旧版 JSON 持久化状态夹具（随后经一次性迁移脚本转 SQLite：history.jsonl + artifacts/）
        let store = BotStore(rootURL: homeURL)
        let configDir = homeURL.appendingPathComponent("config", isDirectory: true)
        let stateDir = homeURL.appendingPathComponent("state", isDirectory: true)
        let runDir = store.runDirURL
        let alphaWorkspace = homeURL.appendingPathComponent("bots/bot-alpha", isDirectory: true)
        let betaWorkspace = homeURL.appendingPathComponent("bots/bot-beta", isDirectory: true)
        for dir in [configDir, stateDir, runDir, store.logsDirURL, alphaWorkspace, betaWorkspace] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let fixtureEncoder = JSONEncoder()
        fixtureEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        fixtureEncoder.dateEncodingStrategy = .iso8601
        func writeFixture<T: Encodable>(_ value: T, to fileName: String) throws {
            let data = try fixtureEncoder.encode(value)
            try data.write(to: stateDir.appendingPathComponent(fileName), options: .atomic)
        }
        func writeConfigFixture<T: Encodable>(_ value: T, to fileName: String) throws {
            let data = try fixtureEncoder.encode(value)
            try data.write(to: configDir.appendingPathComponent(fileName), options: .atomic)
        }
        func writeRawFixture(_ value: Any, to url: URL) throws {
            let data = try JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        }

        let createdAt = Date(timeIntervalSince1970: 1_797_320_000)
        let botAlpha = Bot(
            id: "bot-alpha",
            name: "Alpha",
            agentId: "codex",
            workspacePath: alphaWorkspace.path,
            createdAt: createdAt,
            summary: "主助理",
            avatar: "🦊",
            isLead: true
        )
        let botBeta = Bot(
            id: "bot-beta",
            name: "Beta",
            agentId: "claude-code",
            workspacePath: betaWorkspace.path,
            createdAt: createdAt.addingTimeInterval(10),
            summary: "研发助手",
            isLead: false
        )
        // 按预期顺序写入 bots.json（botBeta 在前、botAlpha 在后）
        try writeFixture([botBeta, botAlpha], to: "bots.json")

        // 写入 1 条当前任务（已回复完成，供 markUnread 回退游标验证）
        let replyTime = Date(timeIntervalSince1970: 1_797_321_000)
        let currentTask = DispatchTask(
            id: "task-interop-01",
            botId: botAlpha.id,
            botName: botAlpha.name,
            prompt: "检查协议互通",
            displayPrompt: "检查协议互通", threadId: botAlpha.id,
            createdAt: createdAt.addingTimeInterval(30),
            completedAt: replyTime,
            status: .completed,
            reply: TaskReply(text: "Protocol v13 互通正常", createdAt: replyTime)
        )
        try writeFixture([currentTask], to: "tasks.json")

        // 在 Alpha 工作区写入 3 条历史归档任务（history.jsonl），验证 taskHistory 分页
        let historyEncoder = JSONEncoder()
        historyEncoder.dateEncodingStrategy = .iso8601
        var historyLines = Data()
        for idx in 1...3 {
            let archivedTask = DispatchTask(
                id: "hist-0\(idx)",
                botId: botAlpha.id,
                botName: botAlpha.name,
                prompt: "历史问题 \(idx)",
                displayPrompt: "历史问题 \(idx)", threadId: botAlpha.id,
                createdAt: Date(timeIntervalSince1970: 1_797_310_000 + Double(idx * 60)),
                completedAt: Date(timeIntervalSince1970: 1_797_310_010 + Double(idx * 60)),
                status: .completed,
                reply: TaskReply(text: "历史回复 \(idx)", createdAt: Date(timeIntervalSince1970: 1_797_310_010 + Double(idx * 60)))
            )
            historyLines.append(try historyEncoder.encode(archivedTask))
            historyLines.append(0x0A)
        }
        try historyLines.write(to: alphaWorkspace.appendingPathComponent("history.jsonl"))

        // 写入 1 张交互卡片
        let surface = BotSurface(
            id: "surf-1",
            botId: botAlpha.id,
            taskId: currentTask.id,
            mode: .interactive,
            status: .active,
            title: "联调确认卡",
            components: [["id": .string("root"), "component": .string("Text")]],
            data: ["ok": .bool(true)],
            createdAt: createdAt,
            updatedAt: createdAt
        )
        try writeFixture([surface], to: "surfaces.json")

        // 写入 1 个定时任务
        let schedule = BotSchedule(
            id: "sched-1",
            botId: botAlpha.id,
            name: "晨报",
            kind: .cron(expression: "0 9 * * *"),
            prompt: "汇总今日待办",
            sessionMode: .isolated,
            enabled: true,
            createdAt: createdAt
        )
        try writeFixture([schedule], to: "schedules.json")

        // 写入服务端设置（config/server.json）与已读游标
        var settings = ServerSettings()
        settings.barkPushEnabled = true
        settings.enableRemoteAccess = false
        try writeConfigFixture(settings, to: "server.json")

        let initialCursorDate = replyTime.addingTimeInterval(5)
        try writeFixture([botAlpha.id: initialCursorDate.timeIntervalSince1970], to: "read-cursors.json")

        // 写入旧版 SQLite 迁移所需的 threads.json 与 schema.json（默认话题 + 独立定时话题）
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        func ts(_ date: Date) -> String { isoFormatter.string(from: date) }
        let scheduleThreadID = "thread-\(schedule.id)"
        let scheduleThreadDir = homeURL.appendingPathComponent("threads/\(scheduleThreadID)", isDirectory: true)
        try FileManager.default.createDirectory(at: scheduleThreadDir, withIntermediateDirectories: true)
        try writeRawFixture([
            [
                "id": botAlpha.id, "botId": botAlpha.id, "title": botAlpha.name, "kind": "default",
                "status": "open", "runDir": alphaWorkspace.path, "launchMode": "hosted",
                "agentId": botAlpha.agentId,
                "session": ["integration": "codex", "externalId": "", "state": "none"],
                "generation": 0,
                "createdAt": ts(createdAt), "updatedAt": ts(createdAt), "lastActiveAt": ts(createdAt)
            ],
            [
                "id": botBeta.id, "botId": botBeta.id, "title": botBeta.name, "kind": "default",
                "status": "open", "runDir": betaWorkspace.path, "launchMode": "hosted",
                "agentId": botBeta.agentId,
                "session": ["integration": "claude-code", "externalId": "", "state": "none"],
                "generation": 0,
                "createdAt": ts(createdAt), "updatedAt": ts(createdAt), "lastActiveAt": ts(createdAt)
            ],
            [
                "id": scheduleThreadID, "botId": botAlpha.id, "title": schedule.name, "kind": "schedule",
                "status": "open", "runDir": scheduleThreadDir.path, "launchMode": "hosted",
                "agentId": botAlpha.agentId, "scheduleId": schedule.id,
                "session": ["integration": "codex", "externalId": "", "state": "none"],
                "generation": 0,
                "createdAt": ts(createdAt), "updatedAt": ts(createdAt), "lastActiveAt": ts(createdAt)
            ]
        ], to: stateDir.appendingPathComponent("threads.json"))
        try Data(#"{"version":2}"#.utf8).write(to: stateDir.appendingPathComponent("schema.json"), options: .atomic)

        // 写入 1 个网页制品（artifacts/<id>/meta.json + v1/index.html）
        let contentDir = homeURL.appendingPathComponent("artifacts/demo-page", isDirectory: true)
        let contentV1Dir = contentDir.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: contentV1Dir, withIntermediateDirectories: true)
        let artifactHTML = "<!doctype html><html><body><h1>Hello Go Content</h1></body></html>"
        try artifactHTML.write(to: contentV1Dir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let publishedContent = ArtifactMeta(
            id: "demo-page",
            kind: ArtifactKind.web,
            title: "Demo Page",
            botId: botAlpha.id,
            botName: botAlpha.name,
            currentVersion: 1,
            versions: [
                ArtifactVersion(version: 1, createdAt: createdAt, entryFile: "index.html", fileCount: 1, totalBytes: artifactHTML.utf8.count)
            ],
            createdAt: createdAt,
            updatedAt: createdAt
        )
        try fixtureEncoder.encode(publishedContent).write(to: contentDir.appendingPathComponent("meta.json"), options: .atomic)
        #expect(publishedContent.id == "demo-page")

        // 1.1 用正式一次性迁移脚本把旧版 JSON 夹具转换成 SQLite（与线上升级路径一致）
        let migrateScript = Self.serverSourceDirectory()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/oneoff/migrate_json_to_sqlite.py")
        let migrateProcess = Process()
        migrateProcess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        migrateProcess.arguments = [
            "python3", migrateScript.path,
            "--home", homeURL.path,
            "--verify-bin", binaryURL.path
        ]
        let migrateErrPipe = Pipe()
        migrateProcess.standardOutput = Pipe()
        migrateProcess.standardError = migrateErrPipe
        try migrateProcess.run()
        migrateProcess.waitUntilExit()
        let migrateErr = String(decoding: migrateErrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard migrateProcess.terminationStatus == 0 else {
            Issue.record("旧版 JSON 夹具迁移 SQLite 失败（exit=\(migrateProcess.terminationStatus)）：\(migrateErr)")
            return
        }

        // 2. 启动真实 Go `lulubot server --listen 127.0.0.1:0 --secrets-store memory`（内存密钥隔离，绝不触碰真实钥匙串）
        let serverProcess = Process()
        serverProcess.executableURL = binaryURL
        serverProcess.arguments = ["server", "--listen", "127.0.0.1:0", "--secrets-store", "memory"]
        var env = ProcessInfo.processInfo.environment
        env["LULUBOT_HOME"] = homeURL.path
        env.removeValue(forKey: SecretName.deepseekAPIKey)
        serverProcess.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        let stdoutCollector = OutputCollector()
        let stderrCollector = OutputCollector()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            stdoutCollector.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            stderrCollector.append(handle.availableData)
        }
        serverProcess.standardOutput = stdoutPipe
        serverProcess.standardError = stderrPipe

        try serverProcess.run()
        defer {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            if serverProcess.isRunning {
                serverProcess.terminate()
                serverProcess.waitUntilExit()
            }
        }

        let socketURL = EngineProtocol.socketURL(store: store)
        let started = try await waitUntil(timeout: Self.serverStartupTimeout) {
            stdoutCollector.parsedWebSocketPort() != nil && FileManager.default.fileExists(atPath: socketURL.path)
        }
        #expect(
            started,
            "Go server 启动超时，stdout=\(stdoutCollector.snapshot()) stderr=\(stderrCollector.snapshot())"
        )
        let wsPort = try #require(stdoutCollector.parsedWebSocketPort())

        // 3. 通过 Unix Socket 连接并校验 snapshot 全字段
        let unixClient = EngineClient(socketURL: socketURL, serverURL: nil, kind: .app)
        defer { unixClient.stop() }

        var unixSnapshot: EngineSnapshot?
        var unixBotEvents: [[Bot]] = []
        var unixCursorEvents: [[String: Date]] = []
        var unixThreadEvents: [ThreadDelta] = []
        unixClient.onSnapshot = { unixSnapshot = $0 }
        unixClient.onEvent = { event in
            switch event {
            case .bots(let bots): unixBotEvents.append(bots)
            case .readCursors(let cursors): unixCursorEvents.append(cursors)
            case .threads(let delta): unixThreadEvents.append(delta)
            default: break
            }
        }
        unixClient.start()
        #expect(await unixClient.waitUntilReady(timeout: Self.waitTimeout))

        let snap = try #require(unixSnapshot)
        #expect(snap.artifacts?.map(\.id) == ["demo-page"])
        // 服务端按 bots 表持久化顺序返回，botBeta 在前、botAlpha 在后
        #expect(snap.bots.map(\.id) == [botBeta.id, botAlpha.id])
        let alphaInSnap = try #require(snap.bots.first { $0.id == botAlpha.id })
        #expect(alphaInSnap.isLead == true)
        #expect(alphaInSnap.avatar == "🦊")
        // 迁移后的默认话题 ID 沿用 botId，独立定时任务为 schedule 话题
        let defaultAlpha = try #require(snap.threads.first { $0.id == botAlpha.id })
        #expect(defaultAlpha.kind == .default)
        #expect(defaultAlpha.botId == botAlpha.id)
        #expect(defaultAlpha.status == .open)
        #expect(snap.threads.contains { $0.botId == botBeta.id && $0.kind == .default })
        #expect(snap.threads.contains { $0.botId == botAlpha.id && $0.kind == .schedule && $0.id == "thread-\(schedule.id)" })
        #expect(snap.threads.allSatisfy { $0.status == .open })
        #expect(snap.tasks.contains { $0.id == currentTask.id && $0.threadId == botAlpha.id && $0.reply?.text == "Protocol v13 互通正常" })
        #expect(snap.surfaces.map(\.id) == [surface.id])
        #expect(snap.schedules.map(\.id) == [schedule.id])
        #expect(snap.serverSettings.barkPushEnabled == true)
        #expect(snap.serverSettings.enableRemoteAccess == false)
        #expect(snap.homeDirectory?.isEmpty == false)
        let snapReadCursor = try #require(snap.readCursors?[botAlpha.id])
        #expect(abs(snapReadCursor.timeIntervalSince(initialCursorDate)) < Self.dateToleranceSeconds)

        // 4. 通过 WebSocket `/v1` 连接并验证同样拿到完整快照与事件广播
        let wsEndpoint = EngineEndpoint.webSocket(host: "127.0.0.1", port: wsPort)
        let wsClient = EngineClient(endpoint: wsEndpoint, serverURL: nil, kind: .mobile)
        defer { wsClient.stop() }

        var wsSnapshot: EngineSnapshot?
        var wsBotEvents: [[Bot]] = []
        var wsCursorEvents: [[String: Date]] = []
        var wsThreadEvents: [ThreadDelta] = []
        wsClient.onSnapshot = { wsSnapshot = $0 }
        wsClient.onEvent = { event in
            switch event {
            case .bots(let bots): wsBotEvents.append(bots)
            case .readCursors(let cursors): wsCursorEvents.append(cursors)
            case .threads(let delta): wsThreadEvents.append(delta)
            default: break
            }
        }
        wsClient.start()
        #expect(await wsClient.waitUntilReady(timeout: Self.waitTimeout))
        #expect(wsSnapshot?.bots.map(\.id) == [botBeta.id, botAlpha.id])
        let cursorBeforeMutations = try #require(wsClient.eventCursor)

        // 4.1 话题管理：createThread / renameThread / closeThread 返回完整话题并实时广播到双端客户端
        let createdReply = try await unixClient.request(.createThread(botId: botAlpha.id, title: "联调话题"))
        guard case .thread(let createdThread) = createdReply else {
            Issue.record("createThread 应返回 .thread")
            return
        }
        #expect(createdThread.botId == botAlpha.id)
        #expect(createdThread.kind == .user)
        #expect(createdThread.status == .open)
        #expect(createdThread.title == "联调话题")
        #expect(try await waitUntil {
            let onWS = wsThreadEvents.contains { $0.upserted.contains { $0.id == createdThread.id } }
            let onUnix = unixThreadEvents.contains { $0.upserted.contains { $0.id == createdThread.id } }
            return onWS && onUnix
        })

        let renamedReply = try await unixClient.request(.renameThread(threadId: createdThread.id, title: "重命名话题"))
        guard case .thread(let renamedThread) = renamedReply else {
            Issue.record("renameThread 应返回 .thread")
            return
        }
        #expect(renamedThread.id == createdThread.id)
        #expect(renamedThread.title == "重命名话题")
        #expect(try await waitUntil {
            wsThreadEvents.contains { $0.upserted.contains { $0.id == createdThread.id && $0.title == "重命名话题" } }
        })

        let closedReply = try await unixClient.request(.closeThread(threadId: createdThread.id))
        guard case .thread(let closedThread) = closedReply else {
            Issue.record("closeThread 应返回 .thread")
            return
        }
        #expect(closedThread.id == createdThread.id)
        #expect(closedThread.status == .closed)
        // 关闭话题经 threads 事件 removedIds 从开放话题列表移除
        #expect(try await waitUntil {
            wsThreadEvents.contains { $0.removedIds.contains(createdThread.id) }
        })

        // 5. setConversationPinned / markUnread / markRead 写回并实时广播到双端客户端
        try await unixClient.request(.setConversationPinned(threadId: botBeta.id, pinned: true))
        #expect(try await waitUntil {
            let pinnedOnWS = wsBotEvents.last?.first { $0.id == botBeta.id }?.isPinned == true
            let pinnedOnUnix = unixBotEvents.last?.first { $0.id == botBeta.id }?.isPinned == true
            return pinnedOnWS && pinnedOnUnix
        })

        try await unixClient.request(.markUnread(threadId: botAlpha.id))
        #expect(try await waitUntil {
            guard let t = wsCursorEvents.last?[botAlpha.id] else { return false }
            return t < replyTime
        })
        let unreadDate = try #require(wsCursorEvents.last?[botAlpha.id])
        #expect(abs(replyTime.timeIntervalSince(unreadDate) - 0.001) < 0.005)

        let markedReadAt = replyTime.addingTimeInterval(30.456)
        try await unixClient.request(.markRead(threadId: botAlpha.id, at: markedReadAt))
        #expect(try await waitUntil {
            guard let t = wsCursorEvents.last?[botAlpha.id] else { return false }
            return abs(t.timeIntervalSince(markedReadAt)) < 0.005
        })

        // 6. resume(cursor) 断开重连按游标补发期间错过的事件（不重拉快照）
        let resumedClient = EngineClient(endpoint: wsEndpoint, serverURL: nil, kind: .mobile)
        defer { resumedClient.stop() }
        var resumedSnapshotCount = 0
        var resumedBotEvents: [[Bot]] = []
        var resumedRexEvents: [Bool] = []
        resumedClient.onSnapshot = { _ in resumedSnapshotCount += 1 }
        resumedClient.onEvent = { event in
            switch event {
            case .bots(let bots): resumedBotEvents.append(bots)
            case .rexInstalled(let installed): resumedRexEvents.append(installed)
            default: break
            }
        }
        resumedClient.resume(from: cursorBeforeMutations)
        resumedClient.start()
        #expect(await resumedClient.waitUntilReady(timeout: Self.waitTimeout))
        #expect(resumedSnapshotCount == 0)
        #expect(resumedBotEvents.last?.first { $0.id == botBeta.id }?.isPinned == true)
        #expect(!resumedRexEvents.isEmpty)
        #expect((resumedClient.eventCursor?.seq ?? 0) > cursorBeforeMutations.seq)

        // 7. taskHistory 分页拉取 history.jsonl
        let firstPageReply = try await wsClient.request(.taskHistory(threadId: botAlpha.id, beforeTaskId: currentTask.id, limit: 2))
        guard case .taskHistory(let firstPage) = firstPageReply else {
            Issue.record("应返回 taskHistory 分页")
            return
        }
        #expect(firstPage.tasks.map(\.id) == ["hist-02", "hist-03"])
        #expect(firstPage.hasMore == true)

        let secondPageReply = try await wsClient.request(.taskHistory(threadId: botAlpha.id, beforeTaskId: "hist-02", limit: 2))
        guard case .taskHistory(let secondPage) = secondPageReply else {
            Issue.record("应返回 taskHistory 第二页")
            return
        }
        #expect(secondPage.tasks.map(\.id) == ["hist-01"])
        #expect(secondPage.hasMore == false)

        // 8. uploadFile + readFile 二进制分块上传与读回 100% 字节一致
        let uploadSource = homeURL.appendingPathComponent("payload.bin")
        let binaryPayload = Data((0..<(EngineClient.fileChunkSize + 137)).map { UInt8(truncatingIfNeeded: ($0 * 31) ^ 0x5A) })
        try binaryPayload.write(to: uploadSource)
        let uploadedPath = try await wsClient.upload(fileURL: uploadSource)
        #expect(uploadedPath.hasSuffix("payload.bin"))
        let downloadedPayload = try await wsClient.readFile(path: uploadedPath, chunkSize: 1 << 20)
        #expect(downloadedPayload == binaryPayload)

        // 9. 制品 HTTP 沙箱托管校验：/artifacts/<id>/ 返回 200 + 严格 CSP，旧 /a/<id>/ 与未知路径返回 426
        let httpSession = Self.makeDirectHTTPSession()
        let contentURL = URL(string: "http://127.0.0.1:\(wsPort)/artifacts/demo-page/")!
        let (contentBody, contentResp) = try await httpSession.data(from: contentURL)
        let contentHTTP = try #require(contentResp as? HTTPURLResponse)
        #expect(contentHTTP.statusCode == 200)
        let csp = contentHTTP.value(forHTTPHeaderField: "Content-Security-Policy") ?? ""
        #expect(csp.contains("sandbox"))
        #expect(csp.contains("connect-src 'none'"))
        #expect(contentHTTP.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
        #expect(String(decoding: contentBody, as: UTF8.self).contains("Hello Go Content"))

        let nonArtifactURL = URL(string: "http://127.0.0.1:\(wsPort)/not-a-valid-http-route")!
        let (_, nonArtifactResp) = try await httpSession.data(from: nonArtifactURL)
        let nonArtifactHTTP = try #require(nonArtifactResp as? HTTPURLResponse)
        #expect(nonArtifactHTTP.statusCode == 426)

        // 10. secretStatus / setSecret 全链路（内存隔离存储，不触碰真实钥匙串）
        let initialSecretReply = try await wsClient.request(.secretStatus(name: SecretName.deepseekAPIKey))
        guard case .secretStatus(let initialSecret) = initialSecretReply else {
            Issue.record("secretStatus 应返回 .secretStatus")
            return
        }
        #expect(initialSecret.isConfigured == false)
        #expect(initialSecret.source == nil)

        let savedSecretReply = try await wsClient.request(.setSecret(name: SecretName.deepseekAPIKey, value: "sk-interop-test-only"))
        guard case .secretStatus(let savedSecret) = savedSecretReply else {
            Issue.record("setSecret 应返回 .secretStatus")
            return
        }
        #expect(savedSecret.isConfigured == true)
        #expect(savedSecret.source == .keychain)

        let queriedSecretReply = try await wsClient.request(.secretStatus(name: SecretName.deepseekAPIKey))
        guard case .secretStatus(let queriedSecret) = queriedSecretReply else {
            Issue.record("写入后 secretStatus 应返回 .secretStatus")
            return
        }
        #expect(queriedSecret.isConfigured == true)
        #expect(queriedSecret.source == .keychain)

        let clearedSecretReply = try await wsClient.request(.setSecret(name: SecretName.deepseekAPIKey, value: nil))
        guard case .secretStatus(let clearedSecret) = clearedSecretReply else {
            Issue.record("清除密钥后 setSecret 应返回 .secretStatus")
            return
        }
        #expect(clearedSecret.isConfigured == false)
        #expect(clearedSecret.source == nil)

        // 11. tailnetStatus 在未启用独立节点时返回 disabled
        let tailnetReply = try await wsClient.request(.tailnetStatus)
        guard case .tailnetStatus(let tailnetState) = tailnetReply else {
            Issue.record("tailnetStatus 应返回 .tailnetStatus")
            return
        }
        #expect(tailnetState == .disabled)

        // 12. 原始帧校验：hello 返回的 build 与 Swift EngineProtocol.buildId 完全一致，且未知方法返回 unknown_method
        let rawConn = try await FrameConnection.connect(to: wsEndpoint)
        defer { rawConn.close() }
        var rawFrames: [InboundServerFrame] = []
        rawConn.start(
            onFrame: { rawFrames.append($0) },
            onClose: {}
        )
        let expectedBuildId = EngineProtocol.buildId(of: binaryURL)
        rawConn.send(ClientFrame(id: 0, request: .hello(protocolVersion: EngineProtocol.version, build: expectedBuildId, client: .tool)))
        #expect(try await waitUntil { rawFrames.count >= 1 })
        guard case .frame(.reply(0, .hello(_, let helloBuild))) = rawFrames[0] else {
            Issue.record("hello 应解码为 hello 应答，实际：\(rawFrames[0])")
            return
        }
        #expect(helloBuild == expectedBuildId)

        let unknownRequest = Data(#"{"id":99,"method":"nonexistent_method"}"#.utf8)
        rawConn.send(encoded: unknownRequest)
        #expect(try await waitUntil { rawFrames.count >= 2 })
        guard case .frame(.reply(let unknownId, .failure(let unknownMessage))) = rawFrames[1] else {
            Issue.record("未知方法应解码为 failure 应答，实际：\(rawFrames[1])")
            return
        }
        #expect(unknownId == 99)
        #expect(!unknownMessage.isEmpty)
        rawConn.close()

        // 12b. v12 客户端连接 v13 server 返回 protocol_mismatch 与升级提示
        let legacyConn = try await FrameConnection.connect(to: wsEndpoint)
        defer { legacyConn.close() }
        var legacyFrames: [InboundServerFrame] = []
        legacyConn.start(
            onFrame: { legacyFrames.append($0) },
            onClose: {}
        )
        legacyConn.send(ClientFrame(id: 1, request: .hello(protocolVersion: 12, build: "legacy-v12", client: .mobile)))
        #expect(try await waitUntil { legacyFrames.count >= 1 })
        guard case .frame(.reply(1, .failure(let legacyMessage))) = legacyFrames[0] else {
            Issue.record("协议不匹配应解码为 failure 应答，实际：\(legacyFrames[0])")
            return
        }
        #expect(legacyMessage.contains("请升级客户端"))

        // 13. P2 项目端到端：EngineSession ↔ Go server 创建 / 更新 / 成员 / 项目话题 / 两段式归档与镜像同步
        let projectClient = EngineClient(endpoint: wsEndpoint, serverURL: nil, kind: .mobile)
        let projectSession = EngineSession(client: projectClient)
        projectSession.start()
        defer { projectClient.stop() }
        #expect(await projectClient.waitUntilReady(timeout: Self.waitTimeout))
        #expect(try await waitUntil { projectSession.mirror.hasLoadedSnapshot })

        let createdProject = try #require(await projectSession.createProject(name: "联调项目"))
        #expect(createdProject.status == .active)
        #expect(createdProject.leadBotId == botAlpha.id)
        #expect(createdProject.memberBotIds.isEmpty)
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id) != nil })
        #expect(projectSession.mirror.activeProjects.map(\.id).contains(createdProject.id))

        let updatedProject = try #require(await projectSession.updateProject(projectId: createdProject.id, name: "联调项目·改名"))
        #expect(updatedProject.name == "联调项目·改名")
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id)?.name == "联调项目·改名" })

        let projectThread = try #require(await projectSession.createProjectThread(
            botId: botAlpha.id,
            projectId: createdProject.id,
            title: "项目话题"
        ))
        #expect(projectThread.projectId == createdProject.id)
        #expect(projectThread.botId == botAlpha.id)
        #expect(try await waitUntil { projectSession.mirror.thread(id: projectThread.id)?.projectId == createdProject.id })
        #expect(projectSession.mirror.projectThreads(projectId: createdProject.id).map(\.id) == [projectThread.id])
        let members = projectSession.mirror.members(of: createdProject.id)
        #expect(members.first?.bot.id == botAlpha.id)
        #expect(members.first?.threads.map(\.thread.id) == [projectThread.id])

        let invitedProject = try #require(await projectSession.inviteProjectMember(projectId: createdProject.id, botId: botBeta.id))
        #expect(invitedProject.memberBotIds == [botBeta.id])
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id)?.memberBotIds == [botBeta.id] })
        let betaThread = try #require(await projectSession.createProjectThread(botId: botBeta.id, projectId: createdProject.id))
        let betaThreadId = betaThread.id
        #expect(try await waitUntil {
            projectSession.mirror.thread(id: betaThreadId)?.botId == botBeta.id
        })
        #expect(projectSession.mirror.thread(id: betaThreadId)?.projectId == createdProject.id)
        let invitedMembers = projectSession.mirror.members(of: createdProject.id)
        #expect(invitedMembers.first { $0.bot.id == botBeta.id }?.role == .invited)
        #expect(invitedMembers.first { $0.bot.id == botBeta.id }?.threads.map(\.thread.id) == [betaThreadId])
        let removedProject = try #require(await projectSession.removeProjectMember(projectId: createdProject.id, botId: botBeta.id))
        #expect(removedProject.memberBotIds.isEmpty)
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id)?.memberBotIds == [] })
        #expect(try await waitUntil { projectSession.mirror.thread(id: betaThreadId) == nil })

        // 归档预检只返回阻塞项与 needsConfirm，不改项目状态
        let precheck = try #require(await projectSession.precheckArchiveProject(projectId: createdProject.id))
        #expect(precheck.needsConfirm)
        #expect(precheck.archived == false)
        #expect(precheck.blockers.isEmpty)
        #expect(projectSession.mirror.project(id: createdProject.id)?.status == .active)

        let archivedProject = try #require(await projectSession.confirmArchiveProject(projectId: createdProject.id))
        #expect(archivedProject.archived)
        #expect(archivedProject.project.status == .archived)
        #expect(archivedProject.project.archivedAt != nil)
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id)?.status == .archived })
        // 归档不关闭话题：成员话题保留开放只读可查，写入与新建被拒
        #expect(projectSession.mirror.thread(id: projectThread.id)?.isOpen == true)
        #expect(projectSession.mirror.isReadOnlyProjectThread(projectThread.id))
        #expect(!wsThreadEvents.contains { $0.removedIds.contains(projectThread.id) })
        #expect(projectSession.mirror.archivedProjects.map(\.id).contains(createdProject.id))
        #expect(projectSession.mirror.projectThreads(projectId: createdProject.id).contains { $0.id == projectThread.id })
        for request in [
            EngineRequest.dispatchUserMessage(threadId: projectThread.id, prompt: "归档后应拒绝", displayPrompt: "归档后应拒绝", segments: nil),
            EngineRequest.createThread(botId: botAlpha.id, title: "归档后新建", projectId: createdProject.id)
        ] {
            do {
                _ = try await projectSession.request(request)
                Issue.record("归档后项目话题应拒绝写入与新建：\(request)")
            } catch {}
        }
        // 长期 Bot 私聊不受归档影响
        let privateThread = try #require(await projectSession.createThread(botId: botBeta.id, title: "长期私聊话题"))
        #expect(privateThread.projectId == nil)
        #expect(try await waitUntil { projectSession.mirror.thread(id: privateThread.id) != nil })
        #expect(projectSession.mirror.threads(for: botBeta.id).map(\.id).contains(privateThread.id))

        // 重复归档幂等且不改变 archivedAt
        let archivedAgain = try #require(await projectSession.confirmArchiveProject(projectId: createdProject.id))
        #expect(archivedAgain.archived)
        let firstArchivedAt = try #require(archivedProject.project.archivedAt)
        let secondArchivedAt = try #require(archivedAgain.project.archivedAt)
        #expect(abs(firstArchivedAt.timeIntervalSince(secondArchivedAt)) < 1)

        // 完整删除已归档项目：项目与项目话题从镜像消失，长期 Bot 私聊保留
        #expect(await projectSession.deleteProject(projectId: createdProject.id))
        #expect(try await waitUntil { projectSession.mirror.project(id: createdProject.id) == nil })
        #expect(try await waitUntil { projectSession.mirror.thread(id: projectThread.id) == nil })
        #expect(projectSession.mirror.thread(id: privateThread.id) != nil)

        // 14. shutdownServer 真正发出 .shutdown 并优雅退出 Go Server 进程（回归验证 isStopped 不再吞掉 .shutdown）
        await unixClient.shutdownServer()
        wsClient.stop()
        resumedClient.stop()

        let exited = try await waitUntil(timeout: Self.waitTimeout) { !serverProcess.isRunning }
        #expect(exited, "shutdownServer 后 Go server 进程应优雅退出")
        #expect(serverProcess.terminationStatus == 0)
    }

    @Test("升级兼容：旧 Protocol v8 server 忽略 v9 hello 时，超时补发 v8 stopServer 帧避免死锁")
    func legacyV8HandshakeTimeoutSendsV8StopFrame() async throws {
        let dir = URL(fileURLWithPath: "/tmp/lb-v8-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let socketPath = dir.appendingPathComponent("server.sock").path
        let fakeBin = dir.appendingPathComponent("fake-lulubot")
        try "#!/bin/sh\nexit 0\n".write(to: fakeBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBin.path)

        // 起一个最小 POSIX Unix Socket 监听，模拟旧 v8 server：吞掉 v9 hello 不回复，等待客户端发来 v8 stopServer
        let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(listenFD >= 0)
        defer { close(listenFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            socketPath.utf8CString.withUnsafeBytes { src in
                buf.copyMemory(from: UnsafeRawBufferPointer(start: src.baseAddress, count: min(buf.count, src.count)))
            }
        }
        let bindOK = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        #expect(bindOK)
        #expect(listen(listenFD, 4) == 0)

        let received = OutputCollector()
        let acceptTask = Task.detached {
            let clientFD = accept(listenFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = read(clientFD, &buf, buf.count)
                if n <= 0 { break }
                received.append(Data(buf[0..<n]))
                if received.snapshot().contains(#""stopServer""#) {
                    break
                }
            }
        }

        let client = EngineClient(
            endpoint: .unix(path: socketPath),
            serverURL: fakeBin,
            kind: .app
        )
        client.localHandshakeTimeout = .milliseconds(150)
        client.start()
        defer { client.stop() }

        let gotLegacyStop = try await waitUntil(timeout: Self.waitTimeout) {
            received.snapshot().contains(#"{"id":0,"request":{"stopServer":{}}}"#)
        }
        acceptTask.cancel()
        #expect(gotLegacyStop, "旧版 v8 server 不回复 v9 hello 时应超时补发 v8 stopServer 控制帧，实际收到：\(received.snapshot())")
    }

    @Test("单二进制 lulubot 路径解析：优先 Contents/Helpers/lulubot，开发态兼容 LULUBOT_SERVER_BIN 与同级目录")
    func bundledServerURLResolution() throws {
        let root = URL(fileURLWithPath: "/tmp/lb-bin-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeExecutable(at url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "#!/bin/sh\nexit 0\n".write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        // 1. 正式 .app 包内优先解析 Contents/Helpers/lulubot
        let appURL = root.appendingPathComponent("LuluBot.app", isDirectory: true)
        let appExe = appURL.appendingPathComponent("Contents/MacOS/LuluBot")
        let bundledHelper = appURL.appendingPathComponent("Contents/Helpers/lulubot")
        try makeExecutable(at: appExe)
        try makeExecutable(at: bundledHelper)

        let envOverride = root.appendingPathComponent("override/lulubot")
        try makeExecutable(at: envOverride)

        let fromApp = EngineProtocol.bundledServerURL(
            bundleURL: appURL,
            executableURL: appExe,
            environment: [EngineProtocol.serverBinaryEnvName: envOverride.path]
        )
        #expect(fromApp?.standardizedFileURL == bundledHelper.standardizedFileURL)

        // 2. 开发态（无 Contents/Helpers/lulubot）优先使用 LULUBOT_SERVER_BIN
        let devDir = root.appendingPathComponent("dev-build", isDirectory: true)
        let devAppExe = devDir.appendingPathComponent("LuluBot")
        let devSibling = devDir.appendingPathComponent("lulubot")
        try makeExecutable(at: devAppExe)
        try makeExecutable(at: devSibling)

        let fromEnv = EngineProtocol.bundledServerURL(
            bundleURL: devDir,
            executableURL: devAppExe,
            environment: [EngineProtocol.serverBinaryEnvName: envOverride.path]
        )
        #expect(fromEnv?.standardizedFileURL == envOverride.standardizedFileURL)

        // 3. 开发态未设环境变量时回退同级构建目录中的 lulubot
        let fromSibling = EngineProtocol.bundledServerURL(
            bundleURL: devDir,
            executableURL: devAppExe,
            environment: [:]
        )
        #expect(fromSibling?.standardizedFileURL == devSibling.standardizedFileURL)
    }
}
