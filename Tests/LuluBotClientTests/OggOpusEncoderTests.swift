import Foundation
import Testing
@testable import LuluBotClient
@testable import LuluBotCore
@testable import LuluBotKit

@MainActor
@Suite("Ogg Opus 编码与语音上传回退")
struct OggOpusEncoderTests {
    /// 生成 16 kHz 单声道 16-bit PCM 正弦波
    private func makePCM(seconds: Double, frequency: Double = 440) -> Data {
        let frames = Int(16_000 * seconds)
        var pcm = Data(capacity: frames * 2)
        for index in 0..<frames {
            let value = Int16((sin(Double(index) * 2 * .pi * frequency / 16_000) * 8_000).rounded())
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { pcm.append(contentsOf: $0) }
        }
        return pcm
    }

    @Test("真实 PCM 编码为 Ogg Opus：可解析、结构合法且时长误差小于 40 ms")
    func encodesPCMToOggOpus() throws {
        let pcm = makePCM(seconds: 0.8)
        let ogg = try #require(OggOpusEncoder.encode(pcm16: pcm))
        #expect(String(decoding: ogg.prefix(4), as: UTF8.self) == "OggS")
        let info = try #require(OggOpusAudio.info(of: ogg))
        #expect(info.channels == 1)
        #expect(info.inputSampleRate == 16_000)
        #expect(info.preSkip == Int(OggOpusAudio.defaultPreSkip))
        #expect(abs(info.duration - 0.8) < 0.04)
        // 24 kbps Opus 应显著小于 16 kHz 16-bit PCM 原始体积
        #expect(ogg.count < pcm.count / 2)
    }

    @Test("编码失败静默回退 WAV；能力位关闭时直接产出 WAV")
    func fallbackToWAV() throws {
        let pcm = makePCM(seconds: 0.2)
        let ogg = try #require(VoiceRecorder.encodeUpload(pcm: pcm, preferOggOpus: true))
        #expect(String(decoding: ogg.prefix(4), as: UTF8.self) == "OggS")

        let wav = try #require(VoiceRecorder.encodeUpload(pcm: pcm, preferOggOpus: false))
        #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        #expect(WAVAudio.info(of: wav)?.duration == 0.2)

        // 1 字节 PCM 无法编码 Opus，必须回退 WAV 不抛错
        let short = Data([0x7F])
        let fallback = try #require(VoiceRecorder.encodeUpload(pcm: short, preferOggOpus: true))
        #expect(fallback == WAVAudio.wav(pcm16: short))
        #expect(VoiceRecorder.encodeUpload(pcm: Data(), preferOggOpus: true) == nil)
    }

    @Test("快照能力位 true 时发送 Ogg Opus；false 或 nil（旧版 server）时发送 WAV")
    func capabilityGatesEncoding() throws {
        let pcm = makePCM(seconds: 0.2)

        func restoredSession(speechAcceptsOggOpus: Bool?) throws -> (EngineSession, EngineClient) {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("lulubot-ogg-cap-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let cache = SnapshotCache(directory: dir)
            let endpoint = EngineEndpoint.unix(path: "/tmp/lulubot-ogg-cap-\(UUID().uuidString).sock")
            let snapshot = EngineSnapshot(
                bots: [], agents: [], threads: [], tasks: [],
                surfaces: [], schedules: [], threadStatuses: [:], sessionTitles: [:],
                threadActivities: [:], subagentsByThread: [:],
                imStatuses: [:], serverSettings: ServerSettings(), sharedSkills: [],
                speechAcceptsOggOpus: speechAcceptsOggOpus
            )
            cache.save(.init(snapshot: snapshot, cursor: EventCursor(epoch: "e", seq: 1)), for: endpoint)
            let client = EngineClient(endpoint: endpoint, serverURL: nil, kind: .mobile)
            let session = EngineSession(client: client, cache: cache)
            session.start()
            return (session, client)
        }

        let enabled = try restoredSession(speechAcceptsOggOpus: true)
        defer { enabled.1.stop() }
        #expect(enabled.0.canSendOggOpus)
        let ogg = try #require(VoiceRecorder.encodeUpload(pcm: pcm, preferOggOpus: enabled.0.canSendOggOpus))
        #expect(String(decoding: ogg.prefix(4), as: UTF8.self) == "OggS")

        for flag in [false, nil] as [Bool?] {
            let disabled = try restoredSession(speechAcceptsOggOpus: flag)
            defer { disabled.1.stop() }
            #expect(!disabled.0.canSendOggOpus)
            let wav = try #require(VoiceRecorder.encodeUpload(pcm: pcm, preferOggOpus: disabled.0.canSendOggOpus))
            #expect(String(decoding: wav.prefix(4), as: UTF8.self) == "RIFF")
        }
    }

    @Test("EngineSnapshot 编解码保留可选字段，旧 JSON 缺失时为 nil")
    func snapshotCodable() throws {
        let missing = try JSONDecoder().decode(EngineSnapshot.self, from: Data("{}".utf8))
        #expect(missing.speechAcceptsOggOpus == nil)
        let decoded = try JSONDecoder().decode(EngineSnapshot.self, from: Data("{\"speechAcceptsOggOpus\":true}".utf8))
        #expect(decoded.speechAcceptsOggOpus == true)
        let encoded = try JSONEncoder().encode(decoded)
        let roundTrip = try JSONDecoder().decode(EngineSnapshot.self, from: encoded)
        #expect(roundTrip.speechAcceptsOggOpus == true)

        let mirror = EngineMirror()
        #expect(mirror.speechAcceptsOggOpus == nil)
        mirror.applySpeechAcceptsOggOpus(true)
        #expect(mirror.snapshot().speechAcceptsOggOpus == true)
    }
}
