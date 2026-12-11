import Foundation
import Testing
@testable import LuluBotCore

@Suite("语音输入：WAV 封装、长按判定与草稿分隔")
struct VoiceInputTests {
    @Test("WAV 头为 44 字节，字段按 16kHz 单声道 16-bit 小端写入，并能原样解析回来")
    func wavHeaderRoundTrip() throws {
        let pcm = Data(repeating: 0x7F, count: 32_000)
        let wav = WAVAudio.wav(pcm16: pcm)
        #expect(wav.count == WAVAudio.headerSize + pcm.count)
        #expect(String(decoding: wav[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: wav[8..<16], as: UTF8.self) == "WAVEfmt ")
        #expect(String(decoding: wav[36..<40], as: UTF8.self) == "data")
        // RIFF 长度 = 36 + 数据长度，小端
        #expect(Array(wav[4..<8]) == [0x24, 0x7D, 0x00, 0x00])
        // 字节率 32000、块对齐 2
        #expect(Array(wav[28..<32]) == [0x00, 0x7D, 0x00, 0x00])
        #expect(Array(wav[32..<34]) == [0x02, 0x00])
        let info = try #require(WAVAudio.info(of: wav))
        #expect(info == WAVAudio.Info(sampleRate: 16_000, channels: 1, bitsPerSample: 16, dataSize: pcm.count))
        #expect(info.duration == 1)
    }

    @Test("解析时跳过 LIST 等附加子块；不是 WAV 时返回 nil")
    func wavInfoSkipsExtraChunks() throws {
        var wav = WAVAudio.wav(pcm16: Data(count: 8))
        // 在 fmt 与 data 之间插入一个奇数长度的 LIST 子块（按偶数对齐补 1 字节）
        let list = Data("LIST".utf8) + Data([3, 0, 0, 0]) + Data([1, 2, 3, 0])
        wav.insert(contentsOf: list, at: 36)
        #expect(WAVAudio.info(of: wav)?.dataSize == 8)
        #expect(WAVAudio.info(of: Data("OggS".utf8) + Data(count: 60)) == nil)
    }

    @Test("按住时长：短于 0.5 秒是误触，否则识别；移出输入框后松手为取消")
    func holdOutcome() {
        let start = Date(timeIntervalSince1970: 0)
        var short = VoiceHold(startedAt: start)
        #expect(short.finish(at: start.addingTimeInterval(0.49)) == .tooShort)

        var normal = VoiceHold(startedAt: start)
        #expect(normal.finish(at: start.addingTimeInterval(0.5)) == .transcribe)

        var cancelled = VoiceHold(startedAt: start)
        cancelled.move(isInside: false)
        #expect(cancelled.finish(at: start.addingTimeInterval(5)) == .cancelled)

        // 移出后又移回来，仍然识别
        var back = VoiceHold(startedAt: start)
        back.move(isInside: false)
        back.move(isInside: true)
        #expect(back.finish(at: start.addingTimeInterval(5)) == .transcribe)
    }

    @Test("60 秒到时自动结束；之后的松手不再处理")
    func holdDeadlineFinishesOnce() {
        let start = Date(timeIntervalSince1970: 0)
        var hold = VoiceHold(startedAt: start)
        #expect(hold.deadline == start.addingTimeInterval(60))
        #expect(hold.finish(at: hold.deadline) == .transcribe)
        #expect(hold.finish(at: hold.deadline.addingTimeInterval(1)) == nil)
        hold.move(isInside: false)
        #expect(hold.isInside)
    }

    @Test("草稿分隔：空草稿或末尾空白不加；英文单词之间加空格；中文直接相连")
    func dictationSeparator() {
        #expect(DictationJoiner.separator(after: "", before: "你好") == "")
        #expect(DictationJoiner.separator(after: "看一下 ", before: "日志") == "")
        #expect(DictationJoiner.separator(after: "第一行\n", before: "hello") == "")
        #expect(DictationJoiner.separator(after: "deploy", before: "now") == " ")
        #expect(DictationJoiner.separator(after: "Done.", before: "Next") == " ")
        #expect(DictationJoiner.separator(after: "帮我看下", before: "日志") == "")
        #expect(DictationJoiner.separator(after: "check", before: "日志") == "")
    }
}
