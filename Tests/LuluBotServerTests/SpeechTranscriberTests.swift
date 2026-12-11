import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LuluBotCore
@testable import LuluBotKit
@testable import LuluBotServer

/// 假的 HTTP 端：按顺序回放预设应答，记录收到的请求与退避等待
private actor FakeASR {
    private var responses: [(Int, Data)]
    private(set) var requests: [URLRequest] = []
    private(set) var sleeps: [Duration] = []

    init(_ responses: [(Int, String)]) {
        self.responses = responses.map { ($0.0, Data($0.1.utf8)) }
    }

    func send(_ request: URLRequest) -> (status: Int, body: Data) {
        requests.append(request)
        return responses.removeFirst()
    }

    func slept(_ duration: Duration) {
        sleeps.append(duration)
    }

    func transcriber(key: String? = "sk-test") -> SpeechTranscriber {
        SpeechTranscriber(
            apiKey: { key },
            keyFilePath: "~/.lulubot/shared/deepseek-api-key",
            send: { await self.send($0) },
            sleep: { await self.slept($0) }
        )
    }
}

@Suite("语音转文字（DeepSeek ASR）")
struct SpeechTranscriberTests {
    private let ok = #"{"request_id":"r1","text":" 帮我看下日志 ","duration_ms":1200}"#
    private let wav = WAVAudio.wav(pcm16: Data(count: 32_000))

    @Test("请求为 multipart 字段 file（a.wav, audio/wav）并带 Bearer 密钥；返回去空白后的文字")
    func sendsMultipartAndParsesText() async throws {
        let fake = FakeASR([(200, ok)])
        let text = try await fake.transcriber().transcribe(wav)
        #expect(text == "帮我看下日志")
        let request = try #require(await fake.requests.first)
        #expect(request.url == SpeechTranscriber.endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let contentType = try #require(request.value(forHTTPHeaderField: "Content-Type"))
        let boundary = try #require(contentType.components(separatedBy: "boundary=").last)
        let body = try #require(request.httpBody)
        let head = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        #expect(body == head + wav + Data("\r\n--\(boundary)--\r\n".utf8))
    }

    @Test("429 / 503 / 504 指数退避最多重试 2 次")
    func retriesRetryableStatuses() async throws {
        let fake = FakeASR([(429, "{}"), (503, "{}"), (200, ok)])
        #expect(try await fake.transcriber().transcribe(wav) == "帮我看下日志")
        #expect(await fake.requests.count == 3)
        #expect(await fake.sleeps == [.milliseconds(500), .seconds(1)])

        let exhausted = FakeASR([(504, "{}"), (504, "{}"), (504, #"{"error":{"message":"timeout"}}"#)])
        await #expect(throws: SpeechTranscriptionError.http(status: 504, message: "timeout")) {
            try await exhausted.transcriber().transcribe(wav)
        }
        #expect(await exhausted.requests.count == 3)
    }

    @Test("400 与其它错误不重试，直接报出服务端原话")
    func doesNotRetryOtherErrors() async throws {
        for status in [400, 401, 500] {
            let fake = FakeASR([(status, #"{"error":{"message":"bad audio"}}"#)])
            await #expect(throws: SpeechTranscriptionError.http(status: status, message: "bad audio")) {
                try await fake.transcriber().transcribe(wav)
            }
            #expect(await fake.requests.count == 1)
        }
    }

    @Test("未配置密钥、非 16-bit WAV、超 8MiB、超 120 秒时不发请求")
    func validatesBeforeSending() async throws {
        let fake = FakeASR([])
        await #expect(throws: SpeechTranscriptionError.notConfigured(keyFilePath: "~/.lulubot/shared/deepseek-api-key")) {
            try await fake.transcriber(key: nil).transcribe(wav)
        }
        await #expect(throws: SpeechTranscriptionError.unsupportedAudio) {
            try await fake.transcriber().transcribe(Data("not a wav".utf8) + Data(count: 64))
        }
        // 8kHz 下 8MiB 多一点：超体积但不超时长之前先报体积
        await #expect(throws: SpeechTranscriptionError.tooLarge) {
            try await fake.transcriber().transcribe(WAVAudio.wav(pcm16: Data(count: SpeechTranscriber.maxBytes), sampleRate: 48_000))
        }
        await #expect(throws: SpeechTranscriptionError.tooLong) {
            try await fake.transcriber().transcribe(WAVAudio.wav(pcm16: Data(count: WAVAudio.byteRate * 121)))
        }
        #expect(await fake.requests.isEmpty)
    }

    @Test("未配置时提示写明环境变量与密钥文件路径（用户目录缩写成 ~）")
    func notConfiguredMessageNamesKeyFile() {
        let store = BotStore(rootURL: URL(fileURLWithPath: "/Users/someone/.lulubot", isDirectory: true))
        let path = SpeechTranscriber.displayPath(store.speechAPIKeyFileURL.path, home: "/Users/someone")
        #expect(path == "~/.lulubot/shared/deepseek-api-key")
        #expect(SpeechTranscriber.displayPath("/srv/lulubot/shared/deepseek-api-key", home: "/Users/someone") == "/srv/lulubot/shared/deepseek-api-key")
        let message = SpeechTranscriptionError.notConfigured(keyFilePath: path).localizedDescription
        #expect(message.contains("DEEPSEEK_API_KEY"))
        #expect(message.contains("~/.lulubot/shared/deepseek-api-key"))
    }

    @Test("密钥：环境变量优先，其次 server 上的密钥文件，都没有为 nil")
    func resolvesAPIKey() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("asr-key-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(SpeechTranscriber.resolveAPIKey(environment: [:], keyFileURL: file) == nil)
        try "  sk-file\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(SpeechTranscriber.resolveAPIKey(environment: [:], keyFileURL: file) == "sk-file")
        #expect(SpeechTranscriber.resolveAPIKey(environment: ["DEEPSEEK_API_KEY": "sk-env"], keyFileURL: file) == "sk-env")
        #expect(SpeechTranscriber.resolveAPIKey(environment: ["DEEPSEEK_API_KEY": " "], keyFileURL: file) == "sk-file")
    }
}

@MainActor
@Suite("语音转文字经 server 转发")
struct TranscribeAudioServerTests {
    @Test("客户端发 transcribeAudio，server 交给识别模块并以 text 应答；识别失败原样抛给客户端")
    func forwardsThroughEngineServer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let socketURL = URL(fileURLWithPath: "/tmp/lulubot-test-\(UUID().uuidString.prefix(8)).sock")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: socketURL)
            try? FileManager.default.removeItem(atPath: socketURL.path + ".lock")
        }
        let store = BotStore(rootURL: root)
        try store.bootstrap()
        let dispatcher = BotDispatcher(
            store: store,
            runtime: HerdrCoreRuntime(bundledHCPath: "/nonexistent", hcCandidatePaths: []),
            helpers: LuluBotHelpers(mcpPath: "/opt/lulubot-mcp", memoryPath: "/opt/ai-memory")
        )
        let server = EngineServer(engine: BotEngine(store: store, dispatcher: dispatcher), socketURL: socketURL, build: "test")
        let fake = FakeASR([(200, #"{"request_id":"r","text":"你好","duration_ms":800}"#)])
        server.transcriber = await fake.transcriber()
        try server.start()

        let client = EngineClient(socketURL: socketURL, serverURL: nil)
        defer { client.stop() }
        client.start()
        let deadline = ContinuousClock.now + .seconds(5)
        while !client.isReady, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(client.isReady)
        let wav = WAVAudio.wav(pcm16: Data(count: 16_000))
        let reply = try await client.request(.transcribeAudio(wav))
        guard case .text(let text) = reply else {
            Issue.record("应答应为 text")
            return
        }
        #expect(text == "你好")
        #expect(await fake.requests.first?.httpBody?.count ?? 0 > wav.count)

        server.transcriber = await FakeASR([]).transcriber(key: nil)
        do {
            try await client.request(.transcribeAudio(wav))
            Issue.record("未配置密钥时应失败")
        } catch {
            #expect(error.localizedDescription == SpeechTranscriptionError.notConfigured(keyFilePath: "~/.lulubot/shared/deepseek-api-key").localizedDescription)
        }
    }
}
