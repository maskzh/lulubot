import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotIM

@Suite("LuluBotIM Tests")
struct LuluBotIMTests {

    // MARK: - Protobuf Frame Codec

    @Test("FeishuFrame protobuf encode and decode roundtrip")
    func feishuFrameRoundtrip() throws {
        let original = FeishuFrame(
            seqId: 42,
            logId: 987_654_321,
            service: 33554433,
            method: FeishuFrame.methodData,
            headers: [
                FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeEvent),
                FeishuFrameHeader(key: FeishuFrame.headerMessageId, value: "msg-001"),
                FeishuFrameHeader(key: FeishuFrame.headerSum, value: "1"),
                FeishuFrameHeader(key: FeishuFrame.headerSeq, value: "0")
            ],
            payloadEncoding: "none",
            payloadType: "application/json",
            payload: Data("{\"hello\":\"feishu\"}".utf8),
            logIdNew: "trace-abc-123"
        )

        let encoded = original.encode()
        let decoded = try FeishuFrame.decode(from: encoded)
        #expect(decoded == original)
        #expect(decoded.headerValue(for: FeishuFrame.headerType) == FeishuFrame.typeEvent)
        #expect(decoded.headerValue(for: FeishuFrame.headerMessageId) == "msg-001")
    }

    // MARK: - Feishu Event Parser

    @Test("Parse Feishu p2p text message")
    func parseP2PText() throws {
        let eventJSON: [String: Any] = [
            "header": [
                "event_id": "evt_1",
                "event_type": "im.message.receive_v1"
            ],
            "event": [
                "sender": [
                    "sender_type": "user",
                    "sender_id": ["open_id": "ou_user_1"]
                ],
                "message": [
                    "message_id": "om_1",
                    "chat_id": "oc_p2p_1",
                    "chat_type": "p2p",
                    "message_type": "text",
                    "content": "{\"text\":\"你好，帮我查一下日程\"}"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: eventJSON)
        let parsed = FeishuEventParser.parse(eventData: data, botOpenId: "ou_bot_1", policy: IMChannelPolicy())

        #expect(parsed?.messageId == "om_1")
        #expect(parsed?.chatId == "oc_p2p_1")
        #expect(parsed?.chatType == .direct)
        #expect(parsed?.senderId == "ou_user_1")
        #expect(parsed?.text == "你好，帮我查一下日程")
        #expect(parsed?.imageKeys.isEmpty == true)
    }

    @Test("Group chat respects chatScope policy and @Bot mention")
    func parseGroupMentionAndPolicy() throws {
        let mentionedEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_user_2"]],
                "message": [
                    "message_id": "om_group_1",
                    "chat_id": "oc_group_1",
                    "chat_type": "group",
                    "message_type": "text",
                    "content": "{\"text\":\"@_user_1 总结一下今天进展\"}",
                    "mentions": [
                        ["key": "@_user_1", "id": ["open_id": "ou_bot_1"], "name": "鹿鹿"]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: mentionedEvent)

        // 默认策略（单聊 + 群聊 @）：放行并剔除 @_user_1 占位符
        let allowed = FeishuEventParser.parse(eventData: data, botOpenId: "ou_bot_1", policy: IMChannelPolicy())
        #expect(allowed?.chatType == .group)
        #expect(allowed?.text == "总结一下今天进展")

        // 切换为仅单聊策略：群聊消息被忽略
        let directOnly = IMChannelPolicy(chatScope: .directOnly)
        #expect(FeishuEventParser.parse(eventData: data, botOpenId: "ou_bot_1", policy: directOnly) == nil)

        // @ 了别的机器人：忽略
        #expect(FeishuEventParser.parse(eventData: data, botOpenId: "ou_other_bot", policy: IMChannelPolicy()) == nil)
    }

    @Test("Ignore bot self messages and parse post with images respecting receiveImages policy")
    func parsePostAndSelfIgnore() throws {
        let appEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "app"],
                "message": [
                    "message_id": "om_app",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "text",
                    "content": "{\"text\":\"loop\"}"
                ]
            ]
        ]
        let appData = try JSONSerialization.data(withJSONObject: appEvent)
        #expect(FeishuEventParser.parse(eventData: appData, botOpenId: "ou_bot", policy: IMChannelPolicy()) == nil)

        let postContent: [String: Any] = [
            "title": "问题截图",
            "content": [
                [
                    ["tag": "text", "text": "看下报错 "],
                    ["tag": "img", "image_key": "img_v2_abc"]
                ]
            ]
        ]
        let postContentString = String(decoding: try JSONSerialization.data(withJSONObject: postContent), as: UTF8.self)
        let postEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_post",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "post",
                    "content": postContentString
                ]
            ]
        ]
        let postData = try JSONSerialization.data(withJSONObject: postEvent)

        let withImages = FeishuEventParser.parse(eventData: postData, botOpenId: "ou_bot", policy: IMChannelPolicy(receiveImages: true))
        #expect(withImages?.text == "问题截图\n看下报错")
        #expect(withImages?.imageKeys == ["img_v2_abc"])

        let withoutImages = FeishuEventParser.parse(eventData: postData, botOpenId: "ou_bot", policy: IMChannelPolicy(receiveImages: false))
        #expect(withoutImages?.text == "问题截图\n看下报错")
        #expect(withoutImages?.imageKeys.isEmpty == true)
    }

    @Test("Parse Feishu file message")
    func parseFileMessage() throws {
        let fileEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_file_1",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "file",
                    "content": "{\"file_key\":\"file_v2_xyz\",\"file_name\":\"架构方案.pdf\"}"
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: fileEvent)
        let parsed = FeishuEventParser.parse(eventData: data, botOpenId: "ou_bot", policy: IMChannelPolicy())
        #expect(parsed?.text.isEmpty == true)
        #expect(parsed?.files == [FeishuFileAttachment(fileKey: "file_v2_xyz", fileName: "架构方案.pdf")])
    }

    @Test("Parse Feishu interactive card message in both event and schema 2.0 formats")
    func parseInteractiveCard() throws {
        // 格式 1：飞书 im.message.receive_v1 推送的降级卡片结构（title + 二维 elements）
        let pushedCard: [String: Any] = [
            "title": "告警通知",
            "elements": [
                [
                    ["tag": "text", "text": "服务异常："],
                    ["tag": "a", "text": "查看详情", "href": "https://example.com/alert"]
                ],
                [
                    ["tag": "img", "image_key": "img_v2_card"],
                    ["tag": "button", "text": "认领"]
                ]
            ]
        ]
        let pushedEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_card_1",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "interactive",
                    "content": String(decoding: try JSONSerialization.data(withJSONObject: pushedCard), as: UTF8.self)
                ]
            ]
        ]
        let parsedPushed = FeishuEventParser.parse(
            eventData: try JSONSerialization.data(withJSONObject: pushedEvent),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedPushed?.text == "告警通知\n服务异常：[查看详情](https://example.com/alert)\n[认领]")
        #expect(parsedPushed?.imageKeys == ["img_v2_card"])

        // 格式 2：Schema 2.0 卡片结构（header + body.elements）
        let schema2Card: [String: Any] = [
            "schema": "2.0",
            "header": ["title": ["tag": "plain_text", "content": "发布单"]],
            "body": [
                "elements": [
                    ["tag": "markdown", "content": "**状态**：已上线"],
                    ["tag": "img", "img_key": "img_v2_schema2"]
                ]
            ]
        ]
        let schema2Event: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_card_2",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "interactive",
                    "content": String(decoding: try JSONSerialization.data(withJSONObject: schema2Card), as: UTF8.self)
                ]
            ]
        ]
        let parsedSchema2 = FeishuEventParser.parse(
            eventData: try JSONSerialization.data(withJSONObject: schema2Event),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedSchema2?.text == "发布单\n**状态**：已上线")
        #expect(parsedSchema2?.imageKeys == ["img_v2_schema2"])
    }

    // MARK: - Markdown Formatter & Deduplicator

    @Test("FeishuMarkdownFormatter splits long content and builds schema 2.0 card")
    func markdownFormatter() throws {
        let chunks = FeishuMarkdownFormatter.splitChunks("第一段\n\n第二段\n\n第三段", maxLength: 5)
        #expect(chunks.count == 3)
        #expect(chunks[0] == "第一段")
        #expect(chunks[1] == "第二段")
        #expect(chunks[2] == "第三段")

        let cardString = try FeishuMarkdownFormatter.interactiveCardJSON(markdown: "**Hello**")
        let cardData = Data(cardString.utf8)
        let obj = try #require(JSONSerialization.jsonObject(with: cardData) as? [String: Any])
        #expect(obj["schema"] as? String == "2.0")
    }

    @Test("IMMessageDeduplicator evicts oldest entries at capacity")
    func deduplicatorBehavior() {
        var dedup = IMMessageDeduplicator(capacity: 2)
        #expect(dedup.insertIfNew("m1") == true)
        #expect(dedup.insertIfNew("m1") == false)
        #expect(dedup.insertIfNew("m2") == true)
        #expect(dedup.insertIfNew("m3") == true)
        #expect(dedup.contains("m1") == false)
        #expect(dedup.insertIfNew("m1") == true)
    }

    // MARK: - IMChannelManager Lifecycle & Routing

    @Test("IMChannelManager syncs bot channels, deduplicates incoming messages, and routes replies")
    func channelManagerLifecycle() async throws {
        let factory = MockIMDriverFactory()
        let manager = IMChannelManager(factory: factory)

        let received = LockedBox<[(String, IMIncomingMessage)]>([])
        await manager.configureHandlers(
            onStateChange: { _, _ in },
            onIncomingMessage: { botId, msg in
                received.withLock { $0.append((botId, msg)) }
            }
        )

        let channel = IMChannelConfig(
            kind: .feishu,
            enabled: true,
            feishu: FeishuChannelConfig(appId: "cli_1", appSecret: "sec_1")
        )
        let bot = Bot(id: "bot-1", name: "测试", agentId: "claude-code", workspacePath: "/tmp/bot-1", imChannels: [channel])

        await manager.sync(bots: [bot])
        // 假工厂在后台登记驱动，等待它完成，避免并行跑测试时偶发读不到
        var found: MockIMDriver?
        let deadline = ContinuousClock.now + .seconds(2)
        while found == nil, ContinuousClock.now < deadline {
            found = await factory.lastDriver
            if found == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let driver = try #require(found)
        #expect(await driver.startCount == 1)

        // 相同配置再次 sync 不重启
        await manager.sync(bots: [bot])
        #expect(await driver.startCount == 1)
        #expect(await driver.stopCount == 0)

        // 发送重复消息 ID，去重器只放行一次
        let incoming = IMIncomingMessage(
            channelId: channel.id,
            channelKind: .feishu,
            messageId: "om_dup",
            chatId: "oc_1",
            chatType: .direct,
            senderId: "ou_1",
            text: "hi"
        )
        await driver.emit(.messageReceived(incoming))
        await driver.emit(.messageReceived(incoming))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(received.value.count == 1)

        // 回传回复路由到对应驱动
        try await manager.sendReply(botId: bot.id, source: incoming.messageSource(), markdown: "收到")
        let sent = await driver.sentReplies
        #expect(sent.count == 1)
        #expect(sent[0].0.markdown == "收到")
        #expect(sent[0].1.replyToMessageId == "om_dup")

        // 禁用渠道后自动停止驱动
        var disabledBot = bot
        disabledBot.imChannels[0].enabled = false
        await manager.sync(bots: [disabledBot])
        #expect(await driver.stopCount == 1)
    }

    // MARK: - Core Model Compatibility & Transcript Filtering

    @Test("TranscriptEntry hides IM tasks when showInDesktopTranscript is false")
    func transcriptHidesBackgroundIMTask() {
        let visibleTask = DispatchTask(
            id: "t1",
            botId: "b1",
            botName: "Bot",
            prompt: "visible",
            imSource: IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "c1", messageId: "m1", chatType: .direct, showInDesktopTranscript: true),
            inboxDirPath: "/tmp/t1",
            status: .completed,
            reply: TaskReply(text: "r1")
        )
        let hiddenTask = DispatchTask(
            id: "t2",
            botId: "b1",
            botName: "Bot",
            prompt: "hidden",
            imSource: IMMessageSource(channelId: "feishu", channelKind: .feishu, chatId: "c1", messageId: "m2", chatType: .direct, showInDesktopTranscript: false),
            inboxDirPath: "/tmp/t2",
            status: .completed,
            reply: TaskReply(text: "r2")
        )

        let entries = TranscriptEntry.timeline(for: [visibleTask, hiddenTask])
        #expect(entries.allSatisfy { $0.task.id == "t1" })
        #expect(entries.count == 2)
    }

    @Test("FeishuAPIClient adds and deletes message reaction with expected payloads")
    func feishuMessageReactionRoundtrip() async throws {
        let recorded = LockedBox<[(method: String, path: String, body: String)]>([])
        MockFeishuURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? ""
            var bodyData = request.httpBody ?? Data()
            if bodyData.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buf, maxLength: buf.count)
                    if count <= 0 { break }
                    bodyData.append(buf, count: count)
                }
            }
            let body = String(decoding: bodyData, as: UTF8.self)
            recorded.withLock { $0.append((method, path, body)) }

            let payload: [String: Any]
            if path.hasSuffix("/tenant_access_token/internal") {
                payload = ["code": 0, "tenant_access_token": "t-mock", "expire": 7200]
            } else if method == "POST", path.hasSuffix("/reactions") {
                payload = ["code": 0, "data": ["reaction_id": "react_123"]]
            } else if method == "DELETE", path.contains("/reactions/") {
                payload = ["code": 0, "data": [:]]
            } else {
                payload = ["code": 0]
            }
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, data)
        }
        defer { MockFeishuURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFeishuURLProtocol.self]
        let session = URLSession(configuration: config)
        let api = FeishuAPIClient(
            config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test", domain: .feishu),
            session: session
        )

        let reactionId = try await api.addReaction(messageId: "om_msg_1", emojiType: "Typing")
        #expect(reactionId == "react_123")
        try await api.deleteReaction(messageId: "om_msg_1", reactionId: reactionId)

        let calls = recorded.value
        #expect(calls.count == 3)
        #expect(calls[1].method == "POST")
        #expect(calls[1].path == "/open-apis/im/v1/messages/om_msg_1/reactions")
        #expect(calls[1].body.contains("\"Typing\""))
        #expect(calls[2].method == "DELETE")
        #expect(calls[2].path == "/open-apis/im/v1/messages/om_msg_1/reactions/react_123")
    }

    // MARK: - Media/Audio/Post Parsing & Inbox InlineToken Mapping

    @Test("Parse Feishu media, audio, and post messages with embedded files")
    func parseMediaAudioAndPostFiles() throws {
        let mediaEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_media_1",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "media",
                    "content": "{\"file_key\":\"file_v2_vid\",\"file_name\":\"演示.mp4\"}"
                ]
            ]
        ]
        let parsedMedia = FeishuEventParser.parse(
            eventData: try JSONSerialization.data(withJSONObject: mediaEvent),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedMedia?.files == [FeishuFileAttachment(fileKey: "file_v2_vid", fileName: "演示.mp4", kind: .video)])

        let audioEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_audio_1",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "audio",
                    "content": "{\"file_key\":\"file_v2_aud\"}"
                ]
            ]
        ]
        let parsedAudio = FeishuEventParser.parse(
            eventData: try JSONSerialization.data(withJSONObject: audioEvent),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedAudio?.files == [FeishuFileAttachment(fileKey: "file_v2_aud", fileName: "file_v2_aud.opus", kind: .audio)])

        let postContent: [String: Any] = [
            "title": "资料汇总",
            "content": [
                [
                    ["tag": "text", "text": "附件如下"],
                    ["tag": "img", "image_key": "img_v2_1"],
                    ["tag": "media", "file_key": "file_v2_clip", "file_name": "录屏.mov"],
                    ["tag": "file", "file_key": "file_v2_doc", "file_name": "说明.pdf"]
                ]
            ]
        ]
        let postEvent: [String: Any] = [
            "header": ["event_type": "im.message.receive_v1"],
            "event": [
                "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                "message": [
                    "message_id": "om_post_files",
                    "chat_id": "oc_1",
                    "chat_type": "p2p",
                    "message_type": "post",
                    "content": String(decoding: try JSONSerialization.data(withJSONObject: postContent), as: UTF8.self)
                ]
            ]
        ]
        let parsedPost = FeishuEventParser.parse(
            eventData: try JSONSerialization.data(withJSONObject: postEvent),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedPost?.text == "资料汇总\n附件如下")
        #expect(parsedPost?.imageKeys == ["img_v2_1"])
        #expect(parsedPost?.files == [
            FeishuFileAttachment(fileKey: "file_v2_clip", fileName: "录屏.mov", kind: .video),
            FeishuFileAttachment(fileKey: "file_v2_doc", fileName: "说明.pdf", kind: .file)
        ])
    }

    @Test("Parse Feishu post top-level files array with folder skip, locale fallback, and deduplication")
    func parsePostTopLevelFiles() throws {
        func makePostEvent(messageId: String, postContent: [String: Any]) throws -> Data {
            let contentString = String(decoding: try JSONSerialization.data(withJSONObject: postContent), as: UTF8.self)
            let event: [String: Any] = [
                "header": ["event_type": "im.message.receive_v1"],
                "event": [
                    "sender": ["sender_type": "user", "sender_id": ["open_id": "ou_1"]],
                    "message": [
                        "message_id": messageId,
                        "chat_id": "oc_1",
                        "chat_type": "p2p",
                        "message_type": "post",
                        "content": contentString
                    ]
                ]
            ]
            return try JSONSerialization.data(withJSONObject: event)
        }

        // 1. 真实客户端「文本 + 文件」post：顶层 content + files，跳过文件夹、缺省文件名回退 file_key、与段落 tag: "file" 去重
        let clientPost: [String: Any] = [
            "title": "",
            "content": [
                [
                    ["tag": "text", "text": "帮我看看这份文档"],
                    ["tag": "file", "file_key": "file_v2_dup", "file_name": "重复.pdf"]
                ]
            ],
            "files": [
                ["file_key": "file_v2_dup", "file_name": "重复副本.pdf"],
                ["file_key": "file_v2_folder", "file_name": "目录", "is_folder": true],
                ["file_key": "file_v2_report", "file_name": "周报.docx", "is_folder": false],
                ["file_key": "file_v2_noname"]
            ]
        ]
        let parsedClient = FeishuEventParser.parse(
            eventData: try makePostEvent(messageId: "om_post_top_1", postContent: clientPost),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedClient?.text == "帮我看看这份文档")
        #expect(parsedClient?.files == [
            FeishuFileAttachment(fileKey: "file_v2_dup", fileName: "重复.pdf", kind: .file),
            FeishuFileAttachment(fileKey: "file_v2_report", fileName: "周报.docx", kind: .file),
            FeishuFileAttachment(fileKey: "file_v2_noname", fileName: "file_v2_noname", kind: .file)
        ])

        // 2. 仅含顶层 files（无 content）
        let filesOnlyPost: [String: Any] = [
            "files": [
                ["file_key": "file_v2_only", "file_name": "单独附件.zip"]
            ]
        ]
        let parsedFilesOnly = FeishuEventParser.parse(
            eventData: try makePostEvent(messageId: "om_post_top_2", postContent: filesOnlyPost),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedFilesOnly?.text.isEmpty == true)
        #expect(parsedFilesOnly?.files == [
            FeishuFileAttachment(fileKey: "file_v2_only", fileName: "单独附件.zip", kind: .file)
        ])

        // 3. 多语言壳 zh_cn 内含 files
        let localeInnerPost: [String: Any] = [
            "zh_cn": [
                "title": "归档",
                "content": [[["tag": "text", "text": "见附件"]]],
                "files": [
                    ["file_key": "file_v2_zh", "file_name": "中文附件.pdf"]
                ]
            ]
        ]
        let parsedLocaleInner = FeishuEventParser.parse(
            eventData: try makePostEvent(messageId: "om_post_top_3", postContent: localeInnerPost),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedLocaleInner?.text == "归档\n见附件")
        #expect(parsedLocaleInner?.files == [
            FeishuFileAttachment(fileKey: "file_v2_zh", fileName: "中文附件.pdf", kind: .file)
        ])

        // 4. 多语言壳 zh_cn 回退读取外层 files
        let localeOuterPost: [String: Any] = [
            "zh_cn": [
                "title": "外层附件",
                "content": [[["tag": "text", "text": "请查收"]]]
            ],
            "files": [
                ["file_key": "file_v2_outer", "file_name": "外层.xlsx"]
            ]
        ]
        let parsedLocaleOuter = FeishuEventParser.parse(
            eventData: try makePostEvent(messageId: "om_post_top_4", postContent: localeOuterPost),
            botOpenId: "ou_bot",
            policy: IMChannelPolicy()
        )
        #expect(parsedLocaleOuter?.text == "外层附件\n请查收")
        #expect(parsedLocaleOuter?.files == [
            FeishuFileAttachment(fileKey: "file_v2_outer", fileName: "外层.xlsx", kind: .file)
        ])
    }

    @Test("Build inbox payload for image-only, file-only, media, and mixed text+attachments messages")
    func buildInboxPayloadSegments() throws {
        // 1. 纯图片：只展示单个 .image 胶囊，无多余空文本
        let imageMsg = IMIncomingMessage(
            channelId: "feishu",
            channelKind: .feishu,
            messageId: "om_img",
            chatId: "oc_1",
            chatType: .direct,
            senderId: "ou_1",
            text: "   ",
            attachments: [
                IMIncomingAttachment(kind: .image, localPath: "/tmp/shot.png", fileName: "shot.png")
            ]
        )
        let imagePayload = imageMsg.buildInboxPayload()
        #expect(imagePayload.displayPrompt.isEmpty)
        #expect(imagePayload.segments?.count == 1)
        let imgToken = try #require(imagePayload.segments?.inlineTokens.first)
        #expect(imgToken.kind == .image)
        #expect(imgToken.title == "shot.png")
        #expect(imgToken.symbol == "photo")
        #expect(imgToken.openPathOrURL == "/tmp/shot.png")
        #expect(imgToken.contextKey == imagePayload.context.attachments.first?.id)

        // 2. 纯文件：PDF 走 .file + doc.richtext；以文件形式发来的视频/音频自动细分为 .video / .audio
        let fileMsg = IMIncomingMessage(
            channelId: "feishu",
            channelKind: .feishu,
            messageId: "om_files",
            chatId: "oc_1",
            chatType: .direct,
            senderId: "ou_1",
            text: "",
            attachments: [
                IMIncomingAttachment(kind: .file, localPath: "/tmp/架构方案.pdf", fileName: "架构方案.pdf"),
                IMIncomingAttachment(kind: .file, localPath: "/tmp/demo.mp4", fileName: "demo.mp4"),
                IMIncomingAttachment(kind: .file, localPath: "/tmp/voice.m4a", fileName: "voice.m4a")
            ]
        )
        let filePayload = fileMsg.buildInboxPayload()
        #expect(filePayload.displayPrompt.isEmpty)
        let fileTokens = filePayload.segments?.inlineTokens ?? []
        #expect(fileTokens.count == 3)
        #expect(fileTokens[0].kind == .file)
        #expect(fileTokens[0].symbol == "doc.richtext")
        #expect(fileTokens[0].title == "架构方案.pdf")
        #expect(fileTokens[1].kind == .video)
        #expect(fileTokens[1].symbol == "film")
        #expect(fileTokens[2].kind == .audio)
        #expect(fileTokens[2].symbol == "waveform")
        #expect(filePayload.segments?.plainText == "@架构方案.pdf @demo.mp4 @voice.m4a")

        // 3. 文字 + 多附件：胶囊与正文自然衔接
        let mixedMsg = IMIncomingMessage(
            channelId: "feishu",
            channelKind: .feishu,
            messageId: "om_mix",
            chatId: "oc_group",
            chatType: .group,
            senderId: "ou_1",
            text: "请帮我核对这两份材料",
            attachments: [
                IMIncomingAttachment(kind: .image, localPath: "/tmp/a.png", fileName: "a.png"),
                IMIncomingAttachment(kind: .file, localPath: "/tmp/b.pdf", fileName: "b.pdf")
            ]
        )
        let mixedPayload = mixedMsg.buildInboxPayload()
        #expect(mixedPayload.displayPrompt == "请帮我核对这两份材料")
        #expect(mixedPayload.effectivePrompt == "请帮我核对这两份材料")
        #expect(mixedPayload.segments?.inlineTokens.map(\.title) == ["a.png", "b.pdf"])
        #expect(mixedPayload.segments?.plainText == "@a.png @b.pdf 请帮我核对这两份材料")
    }

    @Test("BotStore archives Feishu attachments and remaps InlineToken paths for both task and follow-up")
    func writeInboxRemapsFeishuAttachmentTokens() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("lulubot-im-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let workspaceDir = tempRoot.appendingPathComponent("bot-workspace", isDirectory: true)
        try fm.createDirectory(at: workspaceDir, withIntermediateDirectories: true)

        let store = BotStore(rootURL: tempRoot.appendingPathComponent("store", isDirectory: true))
        let bot = Bot(id: "bot-feishu", name: "飞书助手", agentId: "claude-code", workspacePath: workspaceDir.path)

        // 准备两个临时下载文件（模拟 FeishuAPIClient 下载到临时目录）
        let tempImage = tempRoot.appendingPathComponent("dl-img.png")
        let tempDoc = tempRoot.appendingPathComponent("架构设计.pdf")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: tempImage)
        try Data("%PDF-1.4\n".utf8).write(to: tempDoc)

        // 1. 新任务：图片 + 文本
        let firstMsg = IMIncomingMessage(
            channelId: "feishu",
            channelKind: .feishu,
            messageId: "om_1",
            chatId: "oc_1",
            chatType: .direct,
            senderId: "ou_1",
            text: "看看这张图",
            attachments: [
                IMIncomingAttachment(kind: .image, localPath: tempImage.path, fileName: "dl-img.png")
            ]
        )
        let firstPayload = firstMsg.buildInboxPayload()
        let task = try store.writeInboxBundle(
            for: bot,
            prompt: firstPayload.effectivePrompt,
            displayPrompt: firstPayload.displayPrompt,
            segments: firstPayload.segments,
            imSource: firstMsg.messageSource(),
            context: firstPayload.context
        )
        _ = try store.updateTask(id: task.id) { $0.status = .running }

        // 2. 进行中补充：纯文件
        let followUpMsg = IMIncomingMessage(
            channelId: "feishu",
            channelKind: .feishu,
            messageId: "om_2",
            chatId: "oc_1",
            chatType: .direct,
            senderId: "ou_1",
            text: "",
            attachments: [
                IMIncomingAttachment(kind: .file, localPath: tempDoc.path, fileName: "架构设计.pdf")
            ]
        )
        let followUpPayload = followUpMsg.buildInboxPayload()
        let (_, followUp) = try #require(try store.appendFollowUp(
            toTask: task.id,
            for: bot,
            prompt: followUpPayload.effectivePrompt,
            displayPrompt: followUpPayload.displayPrompt,
            segments: followUpPayload.segments,
            context: followUpPayload.context
        ))

        // 删除原始临时文件，验证归档后的路径仍完整可达
        try fm.removeItem(at: tempImage)
        try fm.removeItem(at: tempDoc)

        let taskToken = try #require(task.segments?.inlineTokens.first)
        let taskArchivedPath = try #require(taskToken.openPathOrURL)
        #expect(taskArchivedPath != tempImage.path)
        #expect(taskArchivedPath.contains("/inbox/\(task.id)/attachments/"))
        #expect(taskToken.detail == taskArchivedPath)
        #expect(fm.fileExists(atPath: taskArchivedPath))

        let followUpToken = try #require(followUp.segments?.inlineTokens.first)
        let followUpArchivedPath = try #require(followUpToken.openPathOrURL)
        #expect(followUpArchivedPath != tempDoc.path)
        #expect(followUpArchivedPath.contains("/inbox/\(followUp.id)/attachments/"))
        #expect(followUpToken.detail == followUpArchivedPath)
        #expect(followUpToken.kind == .file)
        #expect(followUpToken.title == "架构设计.pdf")
        #expect(fm.fileExists(atPath: followUpArchivedPath))
    }
}

// MARK: - Test Doubles

private final class MockFeishuURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private actor MockIMDriver: IMChannelDriver {
    nonisolated let kind: IMChannelKind = .feishu
    var startCount = 0
    var stopCount = 0
    var sentReplies: [(IMOutgoingMessage, IMReplyTarget)] = []
    var sentCards: [(BotSurface, IMReplyTarget)] = []
    var updatedCards: [(String, BotSurface)] = []
    private var handler: (@Sendable (IMDriverEvent) -> Void)?
    private var cardActionHandler: (@Sendable (IMCardActionEvent) async -> IMCardActionResponse?)?

    func start(
        onEvent: @escaping @Sendable (IMDriverEvent) -> Void,
        onCardAction: (@Sendable (IMCardActionEvent) async -> IMCardActionResponse?)?
    ) async {
        startCount += 1
        handler = onEvent
        cardActionHandler = onCardAction
        onEvent(.stateChanged(.connected(botDisplayName: "MockBot")))
    }

    func stop() async {
        stopCount += 1
        handler?(.stateChanged(.disconnected))
        handler = nil
        cardActionHandler = nil
    }

    func sendReply(_ message: IMOutgoingMessage, to target: IMReplyTarget) async throws {
        sentReplies.append((message, target))
    }

    func sendCard(_ surface: BotSurface, to target: IMReplyTarget) async throws -> String {
        sentCards.append((surface, target))
        return "om_mock_card_\(sentCards.count)"
    }

    func updateCard(messageId: String, surface: BotSurface) async throws {
        updatedCards.append((messageId, surface))
    }

    func emit(_ event: IMDriverEvent) {
        handler?(event)
    }

    func emitCardAction(_ action: IMCardActionEvent) async -> IMCardActionResponse? {
        await cardActionHandler?(action)
    }
}

private actor MockIMDriverFactory: IMDriverFactory {
    var lastDriver: MockIMDriver?

    nonisolated func makeDriver(botId: String, config: IMChannelConfig) throws -> any IMChannelDriver {
        let driver = MockIMDriver()
        Task { await self.record(driver) }
        return driver
    }

    private func record(_ driver: MockIMDriver) {
        lastDriver = driver
    }

    func testConnection(config: IMChannelConfig) async throws -> IMTestResult {
        IMTestResult(botDisplayName: "MockBot", detail: "ok")
    }
}

private final class LockedBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func withLock(_ body: (inout T) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body(&storage)
    }
}
