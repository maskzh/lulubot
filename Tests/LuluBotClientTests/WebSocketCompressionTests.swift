import Foundation
import NIOCore
import NIOEmbedded
import NIOHTTP1
import NIOWebSocket
import Testing
@testable import LuluBotKit

@Suite("WebSocket permessage-deflate 压缩与分片重组")
struct WebSocketCompressionTests {
    @Test("大 JSON 负载压缩往返一致且压缩率显著，超出上限时拒绝解压")
    func deflateRoundTripAndOutputLimit() throws {
        let repeated = String(repeating: #"{"id":"task-1","status":"completed","reply":"这是一段可压缩的中文快照内容"},"#, count: 2000)
        let original = Data(repeated.utf8)

        let compressed = try #require(WebSocketDeflate.compress(original))
        #expect(compressed.count < original.count / 4)

        let decoded = try WebSocketDeflate.decompress(compressed, maxOutputBytes: original.count)
        #expect(decoded == original)

        #expect(throws: WebSocketDeflate.DecompressError.outputLimitExceeded) {
            _ = try WebSocketDeflate.decompress(compressed, maxOutputBytes: original.count - 1)
        }
    }

    @Test("协商头识别：仅当服务端回显 permessage-deflate 且带 server_no_context_takeover 时启用")
    func negotiateHeaderDetection() {
        var negotiated = HTTPHeaders()
        negotiated.add(name: "Sec-WebSocket-Extensions", value: "permessage-deflate; client_no_context_takeover; server_no_context_takeover")
        #expect(WebSocketDeflate.isNegotiated(in: negotiated))

        var takeoverOnly = HTTPHeaders()
        takeoverOnly.add(name: "Sec-WebSocket-Extensions", value: "permessage-deflate")
        #expect(!WebSocketDeflate.isNegotiated(in: takeoverOnly))

        let empty = HTTPHeaders()
        #expect(!WebSocketDeflate.isNegotiated(in: empty))
    }

    @Test("分片压缩帧重组保留首片 rsv1 且允许中间穿插 ping 控制帧")
    func fragmentedCompressedFrameReassembly() throws {
        let channel = EmbeddedChannel()
        defer { _ = try? channel.finish() }
        try channel.pipeline.syncOperations.addHandler(WebSocketFrameCodec(isClient: true, perMessageDeflate: true))

        let payload = Data(String(repeating: "hello-lulubot-snapshot-", count: 500).utf8)
        let compressed = try #require(WebSocketDeflate.compress(payload))
        let split = compressed.count / 2

        let first = WebSocketFrame(fin: false, rsv1: true, opcode: .text, data: ByteBuffer(data: compressed.prefix(split)))
        let ping = WebSocketFrame(fin: true, opcode: .ping, data: ByteBuffer(string: "hi"))
        let last = WebSocketFrame(fin: true, rsv1: false, opcode: .continuation, data: ByteBuffer(data: compressed.dropFirst(split)))

        try channel.writeInbound(first)
        #expect(try channel.readInbound(as: ByteBuffer.self) == nil)

        try channel.writeInbound(ping)
        let pong = try #require(try channel.readOutbound(as: WebSocketFrame.self))
        #expect(pong.opcode == .pong)

        try channel.writeInbound(last)
        let decodedBuf = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(Data(buffer: decodedBuf) == payload)
    }
}
