import Foundation
import Testing
@testable import LuluBotCore
@testable import LuluBotIM

@Suite("飞书卡片回调、3 秒 ACK 与卡片 API 测试")
struct FeishuCardCallbackTests {

    @Test("FeishuFrame.typeCard 常量与 Protobuf 编解码回环")
    func cardFrameProtobufRoundtrip() throws {
        let frame = FeishuFrame(
            seqId: 7,
            logId: 12345,
            service: 100,
            method: FeishuFrame.methodData,
            headers: [
                FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeCard),
                FeishuFrameHeader(key: FeishuFrame.headerMessageId, value: "card-msg-1")
            ],
            payload: Data("{\"schema\":\"2.0\"}".utf8)
        )
        let decoded = try FeishuFrame.decode(from: frame.encode())
        #expect(decoded == frame)
        #expect(decoded.headerValue(for: FeishuFrame.headerType) == "card")
    }

    @Test("解析 card.action.trigger 回调并还原嵌套 form_value 与 context")
    func parseCardActionTrigger() throws {
        let payload: [String: Any] = [
            "schema": "2.0",
            "header": [
                "event_id": "evt_card_1",
                "event_type": "card.action.trigger"
            ],
            "event": [
                "operator": [
                    "open_id": "ou_operator_1"
                ],
                "action": [
                    "tag": "button",
                    "name": "submit_btn",
                    "value": [
                        A2UIFeishuTranslator.callbackKeySurfaceId: "surf-1",
                        A2UIFeishuTranslator.callbackKeyBotId: "bot-ops",
                        A2UIFeishuTranslator.callbackKeyAction: "deploy",
                        A2UIFeishuTranslator.callbackKeyMode: "blocking",
                        A2UIFeishuTranslator.callbackKeyContext: [
                            "ticket": "OPS-42"
                        ]
                    ],
                    "form_value": [
                        "deploy/env": "prod",
                        "modules": ["gateway", "billing"],
                        "tested": true
                    ]
                ],
                "context": [
                    "open_message_id": "om_card_99",
                    "open_chat_id": "oc_chat_88"
                ]
            ]
        ]

        let data = try JSONSerialization.data(withJSONObject: payload)
        let parsed = try #require(FeishuEventParser.parseCardAction(eventData: data, channelId: "feishu-1"))

        #expect(parsed.channelId == "feishu-1")
        #expect(parsed.channelKind == .feishu)
        #expect(parsed.surfaceId == "surf-1")
        #expect(parsed.botId == "bot-ops")
        #expect(parsed.actionName == "deploy")
        #expect(parsed.mode == .blocking)
        #expect(parsed.context == ["ticket": .string("OPS-42")])
        #expect(parsed.messageId == "om_card_99")
        #expect(parsed.chatId == "oc_chat_88")
        #expect(parsed.operatorOpenId == "ou_operator_1")
        #expect(parsed.formData == [
            "deploy": .object(["env": .string("prod")]),
            "modules": .array([.string("gateway"), .string("billing")]),
            "tested": .bool(true)
        ])
    }

    @Test("FeishuWebSocketClient 处理 card 帧返回带 toast 与只读卡片的 ACK，且支持超时兜底")
    func webSocketCardFrameAckAndTimeout() async throws {
        let api = FeishuAPIClient(config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"))
        let ws = FeishuWebSocketClient(api: api)

        let resolvedSurface = BotSurface(
            id: "surf-1",
            botId: "bot-1",
            mode: .blocking,
            status: .resolved,
            title: "审批",
            components: [["id": .string("root"), "component": .string("Text"), "text": .string("发布单")]],
            lastAction: SurfaceActionRecord(name: "approve")
        )

        let cardFrame = FeishuFrame(
            seqId: 10,
            method: FeishuFrame.methodData,
            headers: [FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeCard)],
            payload: Data("{\"header\":{\"event_type\":\"card.action.trigger\"}}".utf8)
        )

        let result = try #require(await ws.processDataFrame(cardFrame, onCardPayload: { _ in
            FeishuEventParser.encodeCardActionResponse(
                IMCardActionResponse(
                    toastType: "success",
                    toastContent: "已提交（approve）",
                    updatedSurface: resolvedSurface
                )
            )
        }))
        #expect(result.eventPayload == nil)
        #expect(result.ackFrame.headerValue(for: FeishuFrame.headerBizRT) != nil)

        let ackJSON = try #require(JSONSerialization.jsonObject(with: result.ackFrame.payload) as? [String: Any])
        #expect(ackJSON["code"] as? Int == 200)
        let base64Data = try #require(ackJSON["data"] as? String)
        let innerData = try #require(Data(base64Encoded: base64Data))
        let innerJSON = try #require(JSONSerialization.jsonObject(with: innerData) as? [String: Any])
        #expect((innerJSON["toast"] as? [String: Any])?["content"] as? String == "已提交（approve）")
        let cardBlock = try #require(innerJSON["card"] as? [String: Any])
        #expect(cardBlock["type"] as? String == "raw")
        let cardData = try #require(cardBlock["data"] as? [String: Any])
        #expect(cardData["schema"] as? String == "2.0")

        // 超时兜底：慢回调在预算到期后立即回 {"code":200}
        let timedOut = try #require(await ws.processDataFrame(
            cardFrame,
            onCardPayload: { _ in
                try? await Task.sleep(for: .seconds(2))
                return Data("{\"toast\":{\"content\":\"late\"}}".utf8)
            },
            cardTimeoutSeconds: 0.08
        ))
        let fallbackJSON = try #require(JSONSerialization.jsonObject(with: timedOut.ackFrame.payload) as? [String: Any])
        #expect(fallbackJSON["code"] as? Int == 200)
        #expect(fallbackJSON["data"] == nil)
    }

    @Test("FeishuWebSocketClient 对 type=event 承载的 card.action.trigger 走卡片回调并返回业务 ACK，普通事件仍走 eventPayload")
    func webSocketEventTypeCardActionRouting() async throws {
        let api = FeishuAPIClient(config: FeishuChannelConfig(appId: "cli_test", appSecret: "sec_test"))
        let ws = FeishuWebSocketClient(api: api)

        // 1. 飞书长连接真实下发：帧头 type="event"，载荷 header.event_type="card.action.trigger"
        let cardPayload = Data("{\"schema\":\"2.0\",\"header\":{\"event_type\":\"card.action.trigger\"},\"event\":{\"action\":{\"value\":{}}}}".utf8)
        let eventTypedCardFrame = FeishuFrame(
            seqId: 21,
            method: FeishuFrame.methodData,
            headers: [
                FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeEvent),
                FeishuFrameHeader(key: FeishuFrame.headerMessageId, value: "msg-card-event-1")
            ],
            payload: cardPayload
        )

        let cardResult = try #require(await ws.processDataFrame(eventTypedCardFrame, onCardPayload: { receivedPayload in
            #expect(receivedPayload == cardPayload)
            return FeishuEventParser.encodeCardActionResponse(
                IMCardActionResponse(toastType: "info", toastContent: "已收到，处理中")
            )
        }))
        #expect(cardResult.eventPayload == nil)
        let cardAckJSON = try #require(JSONSerialization.jsonObject(with: cardResult.ackFrame.payload) as? [String: Any])
        #expect(cardAckJSON["code"] as? Int == 200)
        let cardAckDataB64 = try #require(cardAckJSON["data"] as? String)
        let cardAckInnerData = try #require(Data(base64Encoded: cardAckDataB64))
        let cardAckInner = try #require(JSONSerialization.jsonObject(with: cardAckInnerData) as? [String: Any])
        #expect((cardAckInner["toast"] as? [String: Any])?["content"] as? String == "已收到，处理中")

        // 2. 分片下发的 type="event" card.action.trigger：首片不回 ACK，收齐后路由到卡片回调
        let splitIdx = cardPayload.count / 2
        let part0 = FeishuFrame(
            seqId: 22,
            method: FeishuFrame.methodData,
            headers: [
                FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeEvent),
                FeishuFrameHeader(key: FeishuFrame.headerMessageId, value: "msg-card-chunked"),
                FeishuFrameHeader(key: FeishuFrame.headerSum, value: "2"),
                FeishuFrameHeader(key: FeishuFrame.headerSeq, value: "0")
            ],
            payload: cardPayload.prefix(splitIdx)
        )
        let part1 = FeishuFrame(
            seqId: 23,
            method: FeishuFrame.methodData,
            headers: [
                FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeEvent),
                FeishuFrameHeader(key: FeishuFrame.headerMessageId, value: "msg-card-chunked"),
                FeishuFrameHeader(key: FeishuFrame.headerSum, value: "2"),
                FeishuFrameHeader(key: FeishuFrame.headerSeq, value: "1")
            ],
            payload: cardPayload.dropFirst(splitIdx)
        )
        let firstChunkResult = await ws.processDataFrame(part0, onCardPayload: { _ in
            Data("{\"toast\":{\"type\":\"info\",\"content\":\"should-not-run\"}}".utf8)
        })
        #expect(firstChunkResult == nil)
        let secondChunkResult = try #require(await ws.processDataFrame(part1, onCardPayload: { assembled in
            #expect(assembled == cardPayload)
            return FeishuEventParser.encodeCardActionResponse(
                IMCardActionResponse(toastType: "success", toastContent: "分片提交成功")
            )
        }))
        #expect(secondChunkResult.eventPayload == nil)
        let chunkAckJSON = try #require(JSONSerialization.jsonObject(with: secondChunkResult.ackFrame.payload) as? [String: Any])
        let chunkAckB64 = try #require(chunkAckJSON["data"] as? String)
        let chunkAckInnerData = try #require(Data(base64Encoded: chunkAckB64))
        let chunkAckInner = try #require(JSONSerialization.jsonObject(with: chunkAckInnerData) as? [String: Any])
        #expect((chunkAckInner["toast"] as? [String: Any])?["content"] as? String == "分片提交成功")

        // 3. 普通消息事件（im.message.receive_v1）仍立即回空 200 ACK 并走 eventPayload，不触发 onCardPayload
        let msgPayload = Data("{\"header\":{\"event_type\":\"im.message.receive_v1\"},\"event\":{}}".utf8)
        let msgFrame = FeishuFrame(
            seqId: 24,
            method: FeishuFrame.methodData,
            headers: [FeishuFrameHeader(key: FeishuFrame.headerType, value: FeishuFrame.typeEvent)],
            payload: msgPayload
        )
        let msgResult = try #require(await ws.processDataFrame(msgFrame, onCardPayload: { _ in
            Issue.record("普通消息事件不应触发卡片回调")
            return nil
        }))
        #expect(msgResult.eventPayload == msgPayload)
        let msgAckJSON = try #require(JSONSerialization.jsonObject(with: msgResult.ackFrame.payload) as? [String: Any])
        #expect(msgAckJSON["code"] as? Int == 200)
        #expect(msgAckJSON["data"] == nil)
    }

    @Test("FeishuAPIClient 发送与 PATCH 更新交互卡片接口")
    func apiSendAndPatchInteractiveCard() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CardMockURLProtocol.self]
        let session = URLSession(configuration: config)

        let capturedMethods = LockedStringArray()
        CardMockURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            let method = request.httpMethod ?? "GET"
            capturedMethods.append("\(method) \(url)")

            if url.contains("/auth/v3/tenant_access_token/internal") {
                return Self.jsonResponse(url: url, object: ["code": 0, "tenant_access_token": "t-card-token", "expire": 7200])
            }
            if url.contains("/im/v1/messages/om_origin/reply") && method == "POST" {
                return Self.jsonResponse(url: url, object: ["code": 0, "data": ["message_id": "om_card_sent_1"]])
            }
            if url.contains("/im/v1/messages/om_card_sent_1") && method == "PATCH" {
                return Self.jsonResponse(url: url, object: ["code": 0])
            }
            return Self.jsonResponse(url: url, object: ["code": 999, "msg": "unexpected \(method) \(url)"])
        }
        defer { CardMockURLProtocol.handler = nil }

        let api = FeishuAPIClient(
            config: FeishuChannelConfig(appId: "cli_1", appSecret: "sec_1"),
            session: session
        )
        let target = IMReplyTarget(chatId: "oc_1", replyToMessageId: "om_origin", chatType: .direct)
        let msgId = try await api.sendInteractiveCard(cardJSON: "{\"schema\":\"2.0\"}", to: target)
        #expect(msgId == "om_card_sent_1")

        try await api.updateInteractiveCard(messageId: msgId, cardJSON: "{\"schema\":\"2.0\",\"body\":{\"elements\":[]}}")
        let calls = capturedMethods.snapshot()
        #expect(calls.contains { $0.hasPrefix("POST ") && $0.contains("/im/v1/messages/om_origin/reply") })
        #expect(calls.contains { $0.hasPrefix("PATCH ") && $0.contains("/im/v1/messages/om_card_sent_1") })
    }

    private static func jsonResponse(url: String, object: [String: Any]) -> (HTTPURLResponse, Data) {
        let response = HTTPURLResponse(
            url: URL(string: url)!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
        return (response, data)
    }
}

private final class CardMockURLProtocol: URLProtocol, @unchecked Sendable {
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

private final class LockedStringArray: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []

    func append(_ value: String) {
        lock.lock()
        defer { lock.unlock() }
        items.append(value)
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return items
    }
}
