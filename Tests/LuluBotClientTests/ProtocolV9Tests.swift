import Foundation
import Testing
import LuluBotCore
@testable import LuluBotKit

@Suite("Protocol v13 跨语言线协议黄金 JSON 校验")
struct ProtocolV9Tests {
    /// 固定基准时间（2026-12-15T09:40:01.000Z）
    private static let fixedDate = Date(timeIntervalSince1970: 1_797_327_601)
    /// 带毫秒的时间（2026-12-15T09:40:01.123Z）
    private static let fractionalDate = Date(timeIntervalSince1970: 1_797_327_601.123)

    private func jsonString<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try EngineProtocol.encode(value), as: UTF8.self)
    }

    @Test("协议版本号为 14")
    func protocolVersionIsFourteen() {
        #expect(EngineProtocol.version == 14)
    }

    @Test("RFC3339 编解码保留毫秒精度并兼容整秒、微秒、纳秒与时区偏移")
    func rfc3339SubsecondAndOffsetSupport() throws {
        // markUnread 回退 0.001s 后的游标不能丢精度
        let base = Self.fractionalDate
        let backedOff = base.addingTimeInterval(-0.001)
        let encodedBase = RFC3339DateCodec.format(base)
        let encodedBackedOff = RFC3339DateCodec.format(backedOff)
        #expect(encodedBase == "2026-12-15T09:40:01.123Z")
        #expect(encodedBackedOff == "2026-12-15T09:40:01.122Z")
        #expect(try #require(RFC3339DateCodec.parse(encodedBackedOff)) < #require(RFC3339DateCodec.parse(encodedBase)))

        // 整秒、毫秒、微秒、纳秒与 ±HH:MM 偏移均应成功解析
        let whole = try #require(RFC3339DateCodec.parse("2026-12-15T09:40:01Z"))
        let millis = try #require(RFC3339DateCodec.parse("2026-12-15T09:40:01.123Z"))
        let micros = try #require(RFC3339DateCodec.parse("2026-12-15T09:40:01.123456Z"))
        let nanos = try #require(RFC3339DateCodec.parse("2026-12-15T09:40:01.123456789Z"))
        let offsetWhole = try #require(RFC3339DateCodec.parse("2026-12-15T17:40:01+08:00"))
        let offsetFrac = try #require(RFC3339DateCodec.parse("2026-12-15T17:40:01.123+08:00"))

        #expect(abs(whole.timeIntervalSince(Self.fixedDate)) < 0.0001)
        #expect(abs(offsetWhole.timeIntervalSince(Self.fixedDate)) < 0.0001)
        #expect(abs(millis.timeIntervalSince(Self.fractionalDate)) < 0.001)
        #expect(abs(micros.timeIntervalSince(Self.fractionalDate)) < 0.001)
        #expect(abs(nanos.timeIntervalSince(Self.fractionalDate)) < 0.001)
        #expect(abs(offsetFrac.timeIntervalSince(Self.fractionalDate)) < 0.001)
    }

    @Test("请求帧：hello（含可选 token）、无参方法、resume、taskHistory、markRead、Base64 与 macResult")
    func requestFramesGoldenJSON() throws {
        // 1. hello 带 token
        let helloWithToken = ClientFrame(
            id: 0,
            request: .hello(protocolVersion: 13, build: "1234-1700000000", client: .mobile, token: "sec-tok")
        )
        #expect(
            try jsonString(helloWithToken)
                == #"{"id":0,"method":"hello","params":{"build":"1234-1700000000","client":"mobile","protocolVersion":13,"token":"sec-tok"}}"#
        )
        let decodedHello = try EngineProtocol.decode(ClientFrame.self, from: EngineProtocol.encode(helloWithToken))
        guard case .hello(let v, let b, let c, let t) = decodedHello.request else {
            Issue.record("应解码为 hello")
            return
        }
        #expect(decodedHello.id == 0 && v == 13 && b == "1234-1700000000" && c == .mobile && t == "sec-tok")

        // 2. hello 不带 token（省略键）
        let helloPlain = ClientFrame(id: 0, request: .hello(protocolVersion: 13, build: "dev", client: .app))
        #expect(
            try jsonString(helloPlain)
                == #"{"id":0,"method":"hello","params":{"build":"dev","client":"app","protocolVersion":13}}"#
        )

        // 3. 无参方法编码为 params: {}，解码兼容省略或 null
        let snapshotReq = ClientFrame(id: 1, request: .snapshot)
        #expect(try jsonString(snapshotReq) == #"{"id":1,"method":"snapshot","params":{}}"#)
        for variant in [
            #"{"id":1,"method":"snapshot"}"#,
            #"{"id":1,"method":"snapshot","params":null}"#,
            #"{"id":1,"method":"snapshot","params":{}}"#
        ] {
            let decoded = try EngineProtocol.decode(ClientFrame.self, from: Data(variant.utf8))
            guard case .snapshot = decoded.request else {
                Issue.record("无参请求应解码为 snapshot：\(variant)")
                return
            }
        }

        // 4. resume 扁平 params
        let resumeReq = ClientFrame(id: 2, request: .resume(EventCursor(epoch: "ep-1", seq: 42)))
        #expect(try jsonString(resumeReq) == #"{"id":2,"method":"resume","params":{"epoch":"ep-1","seq":42}}"#)

        // 5. taskHistory
        let historyReq = ClientFrame(id: 3, request: .taskHistory(threadId: "bot-1", beforeTaskId: "t-9", limit: 50))
        #expect(
            try jsonString(historyReq)
                == #"{"id":3,"method":"taskHistory","params":{"beforeTaskId":"t-9","limit":50,"threadId":"bot-1"}}"#
        )

        // 6. markRead 使用 RFC3339 亚秒时间
        let markReadReq = ClientFrame(id: 4, request: .markRead(threadId: "bot-1", at: Self.fractionalDate))
        #expect(
            try jsonString(markReadReq)
                == #"{"id":4,"method":"markRead","params":{"at":"2026-12-15T09:40:01.123Z","threadId":"bot-1"}}"#
        )

        // 7. uploadFile Base64 二进制
        let uploadReq = ClientFrame(
            id: 5,
            request: .uploadFile(uploadId: "u-1", name: "a.txt", offset: 0, data: Data("hello".utf8), isLast: true)
        )
        #expect(
            try jsonString(uploadReq)
                == #"{"id":5,"method":"uploadFile","params":{"data":"aGVsbG8=","isLast":true,"name":"a.txt","offset":0,"uploadId":"u-1"}}"#
        )

        // 8. macResult 扁平 params
        let macResultReq = ClientFrame(
            id: 6,
            request: .macResult(SystemActionResponse(id: "act-1", ok: true, output: "done"))
        )
        #expect(
            try jsonString(macResultReq)
                == #"{"id":6,"method":"macResult","params":{"id":"act-1","ok":true,"output":"done"}}"#
        )
    }

    @Test("话题管理请求与应答：createThread / closeThread / renameThread 与 thread 结果")
    func threadRequestAndReplyGoldenJSON() throws {
        let create = ClientFrame(id: 11, request: .createThread(botId: "bot-1", title: "调研", targetDir: "/tmp/a"))
        #expect(
            try jsonString(create)
                == #"{"id":11,"method":"createThread","params":{"botId":"bot-1","targetDir":"\/tmp\/a","title":"调研"}}"#
        )
        let createMinimal = ClientFrame(id: 12, request: .createThread(botId: "bot-1", title: nil, targetDir: nil))
        #expect(try jsonString(createMinimal) == #"{"id":12,"method":"createThread","params":{"botId":"bot-1"}}"#)
        let close = ClientFrame(id: 13, request: .closeThread(threadId: "thread-1"))
        #expect(try jsonString(close) == #"{"id":13,"method":"closeThread","params":{"threadId":"thread-1"}}"#)
        let rename = ClientFrame(id: 14, request: .renameThread(threadId: "thread-1", title: "新标题"))
        #expect(
            try jsonString(rename)
                == #"{"id":14,"method":"renameThread","params":{"threadId":"thread-1","title":"新标题"}}"#
        )

        // 按 threadId 寻址的其余请求
        let dispatch = ClientFrame(id: 15, request: .dispatchUserMessage(threadId: "thread-1", prompt: "hi", displayPrompt: "hi", segments: nil, attachments: MessageAttachments(), sendNow: nil))
        #expect(try jsonString(dispatch).contains(#""threadId":"thread-1""#))
        #expect(!(try jsonString(dispatch).contains("conversationId")))
        let stop = ClientFrame(id: 16, request: .stopConversation(threadId: "thread-1"))
        #expect(try jsonString(stop) == #"{"id":16,"method":"stopConversation","params":{"threadId":"thread-1"}}"#)
        let answered = ClientFrame(id: 17, request: .answerBlocked(threadId: "thread-1", text: "ok"))
        #expect(try jsonString(answered) == #"{"id":17,"method":"answerBlocked","params":{"text":"ok","threadId":"thread-1"}}"#)
        let permission = ClientFrame(id: 18, request: .respondToPermission(threadId: "thread-1", allow: true))
        #expect(try jsonString(permission) == #"{"id":18,"method":"respondToPermission","params":{"allow":true,"threadId":"thread-1"}}"#)
        let pin = ClientFrame(id: 19, request: .setConversationPinned(threadId: "thread-1", pinned: true))
        #expect(try jsonString(pin) == #"{"id":19,"method":"setConversationPinned","params":{"pinned":true,"threadId":"thread-1"}}"#)

        // thread 应答分支往返
        let thread = BotThread(
            id: "thread-1",
            botId: "bot-1",
            title: "调研",
            kind: .user,
            lastActiveAt: Self.fixedDate,
            run: ThreadRun(terminalName: "th-123-g2")
        )
        let reply = ServerFrame.reply(id: 20, .thread(thread))
        let encoded = try jsonString(reply)
        #expect(encoded.contains(#""result":{"thread":{"#))
        guard case .reply(20, .thread(let decoded)) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(reply)) else {
            Issue.record("应解码为 .thread")
            return
        }
        #expect(decoded.id == "thread-1" && decoded.botId == "bot-1" && decoded.kind == .user)
        #expect(decoded.run?.terminalName == "th-123-g2")
    }

    @Test("openInRex 可选 threadId 向后兼容：缺省省略字段，显式编码可往返，旧请求可解码")
    func openInRexThreadIdBackwardCompatible() throws {
        let bot = Bot(id: "bot-1", name: "Lulu", agentId: "codex", workspacePath: "/tmp/lulu")
        let legacy = ClientFrame(id: 21, request: .openInRex(bot, subagentName: "sub-worker-a1b2"))
        let legacyJSON = try jsonString(legacy)
        #expect(!legacyJSON.contains("threadId"))
        #expect(legacyJSON.contains(#""method":"openInRex""#))
        #expect(legacyJSON.contains(#""subagentName":"sub-worker-a1b2""#))
        guard case .openInRex(let legacyBot, let legacyThreadId, let legacySubagent) = try EngineProtocol.decode(ClientFrame.self, from: EngineProtocol.encode(legacy)).request else {
            Issue.record("旧 openInRex 请求应可解码")
            return
        }
        #expect(legacyBot.id == "bot-1" && legacyThreadId == nil && legacySubagent == "sub-worker-a1b2")

        let threaded = ClientFrame(id: 22, request: .openInRex(bot, threadId: "thread-1"))
        let threadedJSON = try jsonString(threaded)
        #expect(threadedJSON.contains(#""threadId":"thread-1""#))
        #expect(!threadedJSON.contains("subagentName"))
        guard case .openInRex(let threadedBot, let threadedId, let threadedSubagent) = try EngineProtocol.decode(ClientFrame.self, from: EngineProtocol.encode(threaded)).request else {
            Issue.record("带 threadId 的 openInRex 请求应可解码")
            return
        }
        #expect(threadedBot.id == "bot-1" && threadedId == "thread-1" && threadedSubagent == nil)

        // 旧版 JSON（无 threadId 键）按缺省 nil 解码
        let legacyJSONData = Data("""
        {"id":23,"method":"openInRex","params":{"bot":{"id":"bot-1","name":"Lulu","agentId":"codex","workspacePath":"/tmp/lulu","memoryNamespace":"bot-lulu","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-15T09:40:01.000Z","isLead":false,"imChannels":[],"disabledToolGroups":[]}}}
        """.utf8)
        guard case .openInRex(let plainBot, let plainThreadId, let plainSubagent) = try EngineProtocol.decode(ClientFrame.self, from: legacyJSONData).request else {
            Issue.record("旧版 JSON 应可解码为 openInRex")
            return
        }
        #expect(plainBot.id == "bot-1" && plainThreadId == nil && plainSubagent == nil)
        #expect(SystemActionRequest.openInRexThreadArgument == "thread_id")
    }

    @Test("tailnetPeers：无参请求编码与设备列表往返")
    func tailnetPeersFrames() throws {
        let request = ClientFrame(id: 7, request: .tailnetPeers)
        #expect(try jsonString(request) == #"{"id":7,"method":"tailnetPeers","params":{}}"#)
        for variant in [
            #"{"id":7,"method":"tailnetPeers"}"#,
            #"{"id":7,"method":"tailnetPeers","params":null}"#,
            #"{"id":7,"method":"tailnetPeers","params":{}}"#
        ] {
            let decoded = try EngineProtocol.decode(ClientFrame.self, from: Data(variant.utf8))
            guard case .tailnetPeers = decoded.request else {
                Issue.record("应解码为 tailnetPeers：\(variant)")
                return
            }
        }

        let peer = TailnetPeer(
            name: "mac-mini",
            dnsName: "mac-mini.tail.ts.net",
            address: "100.88.1.3",
            online: true,
            os: "macOS",
            direct: false,
            relay: "hkg"
        )
        let replyFrame = ServerFrame.reply(id: 7, .tailnetPeers([peer]))
        #expect(
            try jsonString(replyFrame)
                == #"{"id":7,"result":{"peers":[{"address":"100.88.1.3","direct":false,"dnsName":"mac-mini.tail.ts.net","name":"mac-mini","online":true,"os":"macOS","relay":"hkg"}]}}"#
        )
        guard case .reply(7, .tailnetPeers(let peers)) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(replyFrame)) else {
            Issue.record("应解码为 tailnetPeers")
            return
        }
        #expect(peers == [peer])

        let emptyFrame = ServerFrame.reply(id: 8, .tailnetPeers([]))
        #expect(try jsonString(emptyFrame) == #"{"id":8,"result":{"peers":[]}}"#)
        guard case .reply(8, .tailnetPeers(let emptyPeers)) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(emptyFrame)) else {
            Issue.record("应解码为空 tailnetPeers")
            return
        }
        #expect(emptyPeers.isEmpty)
    }

    @Test("应答帧：ok、hello、mcpSession(nil) 显式 null、fileChunk、taskHistory、secretStatus 与 error")
    func replyFramesGoldenJSON() throws {
        // 1. ok
        let okFrame = ServerFrame.reply(id: 1, .ok)
        #expect(try jsonString(okFrame) == #"{"id":1,"result":{}}"#)
        guard case .reply(1, .ok) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(okFrame)) else {
            Issue.record("应解码为 .ok")
            return
        }

        // 2. mcpSession(nil) 必须显式保留 "mcpSession": null，且不与 .ok 混淆
        let nilSessionFrame = ServerFrame.reply(id: 2, .mcpSession(nil))
        #expect(try jsonString(nilSessionFrame) == #"{"id":2,"result":{"mcpSession":null}}"#)
        guard case .reply(2, .mcpSession(let session)) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(nilSessionFrame)) else {
            Issue.record("应解码为 .mcpSession(nil)")
            return
        }
        #expect(session == nil)

        // 3. fileChunk Base64
        let chunkFrame = ServerFrame.reply(id: 3, .fileChunk(Data("abc".utf8), totalSize: 1024))
        #expect(try jsonString(chunkFrame) == #"{"id":3,"result":{"data":"YWJj","totalSize":1024}}"#)
        guard case .reply(3, .fileChunk(let data, let totalSize)) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(chunkFrame)) else {
            Issue.record("应解码为 .fileChunk")
            return
        }
        #expect(data == Data("abc".utf8) && totalSize == 1024)

        // 4. secretStatus
        let secretFrame = ServerFrame.reply(id: 4, .secretStatus(SecretStatus(isConfigured: true, source: .environment)))
        #expect(try jsonString(secretFrame) == #"{"id":4,"result":{"secretStatus":{"isConfigured":true,"source":"env"}}}"#)

        // 5. failure -> error{code, message}，并能解码 Go 服务端任意标准错误码
        let failureFrame = ServerFrame.reply(id: 5, .failure("未找到会话"))
        #expect(try jsonString(failureFrame) == #"{"error":{"code":"failed","message":"未找到会话"},"id":5}"#)

        let goErrorJSON = #"{"id":9,"error":{"code":"not_implemented","message":"method createBot is not implemented in M1"}}"#
        guard case .reply(9, .failure(let message)) = try EngineProtocol.decode(ServerFrame.self, from: Data(goErrorJSON.utf8)) else {
            Issue.record("应将 Go error 对象解码为 .failure")
            return
        }
        #expect(message == "method createBot is not implemented in M1")
    }

    @Test("事件帧与反向调用帧：toast、readCursors、imStatuses 数组、notify 与 invoke")
    func eventAndInvokeFramesGoldenJSON() throws {
        // 1. toast 事件帧
        let toastFrame = ServerFrame.event(.toast("已开启新话题", conversationId: "bot-1"), seq: 42)
        #expect(
            try jsonString(toastFrame)
                == #"{"data":{"conversationId":"bot-1","message":"已开启新话题"},"event":"toast","seq":42}"#
        )

        // 2. readCursors 事件帧（RFC3339 毫秒时间）
        let cursorFrame = ServerFrame.event(.readCursors(["bot-1": Self.fractionalDate]), seq: 43)
        #expect(
            try jsonString(cursorFrame)
                == #"{"data":{"readCursors":{"bot-1":"2026-12-15T09:40:01.123Z"}},"event":"readCursors","seq":43}"#
        )

        // 3. imStatuses 事件帧（数组格式而非字典）
        let imKey = IMChannelKey(botId: "bot-1", channelId: "feishu")
        let imFrame = ServerFrame.event(.imStatuses([imKey: .connected(botDisplayName: "Lulu")]), seq: 44)
        #expect(
            try jsonString(imFrame)
                == #"{"data":{"imStatuses":[{"botId":"bot-1","channelId":"feishu","status":{"botDisplayName":"Lulu","state":"connected"}}]},"event":"imStatuses","seq":44}"#
        )
        guard case .event(.imStatuses(let decodedIM), seq: 44) = try EngineProtocol.decode(ServerFrame.self, from: EngineProtocol.encode(imFrame)) else {
            Issue.record("应解码为 imStatuses 事件")
            return
        }
        #expect(decodedIM == [imKey: .connected(botDisplayName: "Lulu")])

        // 4. invoke 反向调用帧
        let invokeFrame = ServerFrame.invoke(SystemActionRequest(
            id: "act-9b2f1c",
            action: SystemActionRequest.openInRexAction,
            arguments: [SystemActionRequest.subagentArgument: "sub-worker-a1b2"],
            botId: "bot-1",
            botName: "Lulu",
            createdAt: Self.fixedDate
        ))
        #expect(
            try jsonString(invokeFrame)
                == #"{"invoke":{"action":"open_in_rex","arguments":{"subagent":"sub-worker-a1b2"},"botId":"bot-1","botName":"Lulu","createdAt":"2026-12-15T09:40:01.000Z","id":"act-9b2f1c"}}"#
        )
    }

    @Test("带标签联合体：IMConnectionState、TailnetStatus、SubagentElapsed 与 BotNotificationKind")
    func taggedUnionsGoldenJSON() throws {
        // IMConnectionState
        #expect(try jsonString(IMConnectionState.disconnected) == #"{"state":"disconnected"}"#)
        #expect(try jsonString(IMConnectionState.connecting) == #"{"state":"connecting"}"#)
        #expect(try jsonString(IMConnectionState.connected(botDisplayName: "Lulu")) == #"{"botDisplayName":"Lulu","state":"connected"}"#)
        #expect(try jsonString(IMConnectionState.failed("bad secret")) == #"{"message":"bad secret","state":"failed"}"#)

        // TailnetStatus（含 "state": "error" 兼容）
        #expect(try jsonString(TailnetStatus.disabled) == #"{"state":"disabled"}"#)
        #expect(try jsonString(TailnetStatus.needsLogin(authURL: "https://login.tailscale.com/a")) == #"{"authURL":"https:\/\/login.tailscale.com\/a","state":"needsLogin"}"#)
        let running = TailnetStatus.running(TailnetNodeInfo(
            dnsName: "mac-lulubot.tail.ts.net",
            address: "100.64.0.1",
            keyExpiry: Self.fixedDate,
            relay: "tok",
            peerCount: 3
        ))
        let runningDecoded = try EngineProtocol.decode(TailnetStatus.self, from: EngineProtocol.encode(running))
        #expect(runningDecoded == running)
        let errorCompat = try EngineProtocol.decode(TailnetStatus.self, from: Data(#"{"state":"error","message":"timeout"}"#.utf8))
        #expect(errorCompat == .failed("timeout"))

        // SubagentElapsed
        let working = SubagentElapsed.working(since: Self.fixedDate)
        #expect(try jsonString(working) == #"{"since":"2026-12-15T09:40:01.000Z","type":"working"}"#)
        let stopped = SubagentElapsed.stopped(seconds: 42)
        #expect(try jsonString(stopped) == #"{"seconds":42,"type":"stopped"}"#)

        // BotNotificationKind 全 8 种分支往返
        let prompt = BotBlockedPrompt(kind: .permission, message: "允许执行命令吗")
        let notifications: [BotNotificationKind] = [
            .reply(summary: "已完成"),
            .taskFailed(reason: "超时"),
            .question(title: "确认发布"),
            .blocked(prompt: prompt),
            .subagentBlocked(subagentName: "sub-1", message: "等待确认"),
            .scheduleFailed(scheduleId: "sched-1", scheduleName: "日报", reason: "网络错误"),
            .scheduleSessionBlocked(prompt: prompt),
            .scheduleSessionError(message: "崩溃")
        ]
        #expect(try jsonString(notifications[0]) == #"{"kind":"reply","summary":"已完成"}"#)
        #expect(try jsonString(notifications[5]) == #"{"kind":"scheduleFailed","reason":"网络错误","scheduleId":"sched-1","scheduleName":"日报"}"#)
        for item in notifications {
            let roundTripped = try EngineProtocol.decode(BotNotificationKind.self, from: EngineProtocol.encode(item))
            #expect(roundTripped == item)
        }
    }

    @Test("EngineSnapshot 的 imStatuses 编码为数组且 readCursors 使用 RFC3339")
    func snapshotWireFormat() throws {
        let imKey = IMChannelKey(botId: "bot-1", channelId: "feishu")
        let thread = BotThread(id: "bot-1", botId: "bot-1", title: "Lulu", kind: .default)
        let snapshot = EngineSnapshot(
            bots: [],
            agents: [],
            threads: [thread],
            tasks: [],
            surfaces: [],
            schedules: [],
            threadStatuses: [:],
            sessionTitles: [:],
            threadActivities: [:],
            subagentsByThread: [:],
            imStatuses: [imKey: .connected(botDisplayName: "Lulu")],
            serverSettings: ServerSettings(),
            sharedSkills: [],
            installedAgentIds: ["codex"],
            readCursors: ["bot-1": Self.fractionalDate],
            isRexInstalled: true,
            botModels: ["bot-1": "gpt-5.4"],
            botUsages: [:],
            homeDirectory: "/Users/alice",
            speechRecognitionAvailable: false
        )
        let data = try EngineProtocol.encode(snapshot)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let threads = try #require(object["threads"] as? [[String: Any]])
        #expect(threads.count == 1 && threads[0]["id"] as? String == "bot-1")
        #expect(object["groups"] == nil)
        #expect(object["botStatuses"] == nil)
        let imArray = try #require(object["imStatuses"] as? [[String: Any]])
        #expect(imArray.count == 1)
        #expect(imArray[0]["botId"] as? String == "bot-1")
        #expect(imArray[0]["channelId"] as? String == "feishu")

        let cursors = try #require(object["readCursors"] as? [String: String])
        #expect(cursors["bot-1"] == "2026-12-15T09:40:01.123Z")

        let decoded = try EngineProtocol.decode(EngineSnapshot.self, from: data)
        #expect(decoded.imStatuses == [imKey: .connected(botDisplayName: "Lulu")])
        #expect(decoded.readCursors?["bot-1"] == Self.fractionalDate)
        #expect(decoded.homeDirectory == "/Users/alice")
    }

    @MainActor
    @Test("未知事件静默降级不抛错，且 EngineClient 仍推进 eventCursor.seq")
    func unknownEventDegradesGracefullyAndAdvancesCursor() throws {
        let raw = Data(#"{"event":"futureTelemetry","seq":99,"data":{"nested":[1,2,3],"flag":true}}"#.utf8)
        let inbound = try EngineProtocol.decodeServerFrame(from: raw)
        guard case .unknownEvent(let name, let seq) = inbound else {
            Issue.record("未知事件应解码为 .unknownEvent")
            return
        }
        #expect(name == "futureTelemetry")
        #expect(seq == 99)

        let client = EngineClient(endpoint: .unix(path: "/tmp/lulubot-unknown-event.sock"), serverURL: nil, kind: .mobile)
        var receivedEvents = 0
        client.onEvent = { _ in receivedEvents += 1 }
        client.resume(from: EventCursor(epoch: "ep-1", seq: 40))

        client.handle(inbound)
        #expect(receivedEvents == 0)
        #expect(client.eventCursor == EventCursor(epoch: "ep-1", seq: 99))
    }

    @Test("话题事件与旧协议兼容字段：threads/threadStatuses/threadActivities/subagents 线格式")
    func threadEventsWireFormat() throws {
        let thread = BotThread(id: "t-1", botId: "bot-1", title: "新话题", kind: .user)
        let delta = ThreadDelta(upserted: [thread], removedIds: ["t-2"])
        let encoded = try jsonString(EngineEvent.threads(delta))
        #expect(encoded.contains(#""event":"threads""#))
        #expect(encoded.contains(#""removedIds":["t-2"]"#))
        let decoded = try EngineProtocol.decode(EngineEvent.self, from: Data(encoded.utf8))
        guard case .threads(let restored) = decoded else {
            Issue.record("应解码为 threads 事件")
            return
        }
        #expect(restored.upserted.map(\.id) == ["t-1"])
        #expect(restored.removedIds == ["t-2"])

        let statuses = try jsonString(EngineEvent.threadStatuses(["t-1": BotRuntimeStatus(state: .working)]))
        #expect(statuses.contains(#""event":"threadStatuses""#))
        #expect(statuses.contains(#""threadStatuses":{"t-1":{"state":"working"}}"#))
        let activities = try jsonString(EngineEvent.threadActivities([:]))
        #expect(activities.contains(#""event":"threadActivities""#))
        let subagents = try jsonString(EngineEvent.subagents([:]))
        #expect(subagents.contains(#""event":"subagents""#))
        #expect(subagents.contains(#""subagentsByThread":{}"#))
    }

    @Test("v11 存量 JSON 与 v13 线格式兼容解码一致：旧任务缺 threadId 回退 botId、旧 Bot 忽略已移除字段")
    func legacyV11JSONCompatDecodesUnderV13() throws {
        let decoder = EngineProtocol.makeDecoder()
        let legacyBot = Data(#"{"id":"b1","name":"Lulu","agentId":"codex","workspacePath":"/tmp/b1","memoryNamespace":"bot-lulu","enabledMCPs":[],"enabledSkills":[],"createdAt":"2026-12-15T09:40:01Z","isLead":false,"herdrSessionName":"bot-lulu","sessionId":"s-1","hasConversation":true}"#.utf8)
        let bot = try decoder.decode(Bot.self, from: legacyBot)
        #expect(bot.id == "b1" && bot.name == "Lulu")

        let legacyTask = Data(#"{"id":"t1","botId":"b1","botName":"Lulu","prompt":"hi","groupId":"g1","createdAt":"2026-12-15T09:40:01Z","status":"completed"}"#.utf8)
        let task = try decoder.decode(DispatchTask.self, from: legacyTask)
        #expect(task.threadId == "b1" && task.conversationId == "b1")
        #expect(task.fromThreadId == nil)

        let legacyEvent = Data(#"{"event":"taskSteps","seq":1,"data":{"task":{"id":"t1","botId":"b1","botName":"Lulu","prompt":"hi","createdAt":"2026-12-15T09:40:01Z","status":"completed"}}}"#.utf8)
        let inbound = try EngineProtocol.decodeServerFrame(from: legacyEvent)
        guard case .frame(.event(.taskSteps(let stepped), seq: 1)) = inbound else {
            Issue.record("旧 taskSteps 帧应兼容解码")
            return
        }
        #expect(stepped.threadId == "b1")
    }
}
