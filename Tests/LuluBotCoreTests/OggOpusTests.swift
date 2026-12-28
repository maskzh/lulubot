import Foundation
import Testing
@testable import LuluBotCore

@Suite("Ogg Opus 封装与解析")
struct OggOpusTests {
    /// 单个测试页的解析结果
    private struct TestPage {
        let headerType: UInt8
        let granule: Int64
        let sequence: UInt32
        let payload: Data
        let crcValid: Bool
    }

    private static func fixture(_ name: String) throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent(name)
        return try Data(contentsOf: url)
    }

    /// 按 Ogg 页结构逐页拆分并校验 CRC
    private func parsePages(_ data: Data) throws -> [TestPage] {
        let bytes = [UInt8](data)
        var pages: [TestPage] = []
        var offset = 0
        while offset < bytes.count {
            try #require(offset + 27 <= bytes.count)
            try #require(String(decoding: bytes[offset..<offset + 4], as: UTF8.self) == "OggS")
            try #require(bytes[offset + 4] == 0)
            let segmentCount = Int(bytes[offset + 26])
            let headerEnd = offset + 27 + segmentCount
            try #require(headerEnd <= bytes.count)
            var payloadLength = 0
            for index in offset + 27..<headerEnd {
                payloadLength += Int(bytes[index])
            }
            let end = headerEnd + payloadLength
            try #require(end <= bytes.count)
            let stored = UInt32(bytes[offset + 22])
                | UInt32(bytes[offset + 23]) << 8
                | UInt32(bytes[offset + 24]) << 16
                | UInt32(bytes[offset + 25]) << 24
            var page = Data(bytes[offset..<end])
            page.replaceSubrange(22..<26, with: [0, 0, 0, 0])
            let sequence = UInt32(bytes[offset + 18])
                | UInt32(bytes[offset + 19]) << 8
                | UInt32(bytes[offset + 20]) << 16
                | UInt32(bytes[offset + 21]) << 24
            let granule = Int64(bitPattern: bytes[offset + 6..<offset + 14].reversed().reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
            pages.append(TestPage(
                headerType: bytes[offset + 5],
                granule: granule,
                sequence: sequence,
                payload: Data(bytes[headerEnd..<end]),
                crcValid: OggOpusAudio.crc32(page) == stored
            ))
            offset = end
        }
        return pages
    }

    @Test("ffmpeg 生成的样本逐页 CRC32 与格式合法，解析时长为 1 秒")
    func ffmpegFixture() throws {
        let data = try Self.fixture("ffmpeg_opus.ogg")
        let pages = try parsePages(data)
        #expect(pages.count >= 3)
        for (index, page) in pages.enumerated() {
            #expect(page.crcValid, "第 \(index) 页 CRC 不匹配")
            #expect(page.sequence == UInt32(index))
        }
        #expect(pages[0].headerType & 0x02 != 0)
        #expect(pages[pages.count - 1].headerType & 0x04 != 0)
        #expect(pages[0].payload.starts(with: Data("OpusHead".utf8)))
        #expect(pages[1].payload.starts(with: Data("OpusTags".utf8)))
        let audioGranules = pages.dropFirst(2).map(\.granule)
        #expect(zip(audioGranules, audioGranules.dropFirst()).allSatisfy { $0 <= $1 })

        let info = try #require(OggOpusAudio.info(of: data))
        #expect(info.channels == 1)
        #expect(info.inputSampleRate == 16_000)
        #expect(abs(info.duration - 1.0) < 0.04)
    }

    @Test("Swift 生成的样本逐页 CRC32 合法，解析时长为 1 秒")
    func swiftFixture() throws {
        let data = try Self.fixture("swift_opus.ogg")
        let pages = try parsePages(data)
        #expect(pages.allSatisfy { $0.crcValid })
        #expect(pages[0].headerType & 0x02 != 0)
        #expect(pages[pages.count - 1].headerType & 0x04 != 0)
        let info = try #require(OggOpusAudio.info(of: data))
        #expect(info.channels == 1)
        #expect(info.inputSampleRate == 16_000)
        #expect(info.preSkip == Int(OggOpusAudio.defaultPreSkip))
        #expect(abs(info.duration - 1.0) < 0.04)
    }

    @Test("lacing 边界：小于 255、等于 255、大于 255 及 255 倍数补 0")
    func lacingBoundaries() {
        #expect(OggOpusAudio.lacing(for: 10) == [10])
        #expect(OggOpusAudio.lacing(for: 254) == [254])
        #expect(OggOpusAudio.lacing(for: 255) == [255, 0])
        #expect(OggOpusAudio.lacing(for: 256) == [255, 1])
        #expect(OggOpusAudio.lacing(for: 510) == [255, 255, 0])
        #expect(OggOpusAudio.lacing(for: 511) == [255, 255, 1])
    }

    @Test("封装结构：BOS/EOS、OpusHead 字段、OpusTags、granule 单调递增与末页精准截尾")
    func encodeStructure() throws {
        let sizes = [10, 254, 255, 256, 510, 600]
        let packets = (0..<120).map { index in
            Data(repeating: UInt8(index % 251), count: sizes[index % sizes.count])
        }
        let preSkip: UInt16 = 312
        let totalSamples = 120 * OggOpusAudio.samplesPerPacket - 312
        let data = try #require(OggOpusAudio.encode(
            packets: packets,
            preSkip: preSkip,
            totalSamples48k: totalSamples
        ))
        let pages = try parsePages(data)
        #expect(pages.allSatisfy { $0.crcValid })
        #expect(pages.count == 5)

        #expect(pages[0].headerType & 0x02 != 0)
        #expect(pages[0].granule == 0)
        let head = [UInt8](pages[0].payload)
        #expect(head.count == 19)
        #expect(String(decoding: head[0..<8], as: UTF8.self) == "OpusHead")
        #expect(head[8] == 1)
        #expect(head[9] == 1)
        #expect(UInt16(head[10]) | UInt16(head[11]) << 8 == preSkip)
        #expect(UInt32(head[12]) | UInt32(head[13]) << 8 | UInt32(head[14]) << 16 | UInt32(head[15]) << 24 == 16_000)
        #expect(head[16] == 0 && head[17] == 0 && head[18] == 0)

        #expect(pages[1].granule == 0)
        #expect(pages[1].payload.starts(with: Data("OpusTags".utf8)))
        #expect(pages[1].payload.range(of: Data("LuluBot".utf8)) != nil)

        let audio = Array(pages.dropFirst(2))
        #expect(audio.count == 3)
        #expect(audio[0].headerType & 0x04 == 0)
        #expect(audio[1].headerType & 0x04 == 0)
        #expect(audio[2].headerType & 0x04 != 0)
        #expect(zip(audio, audio.dropFirst()).allSatisfy { $0.granule < $1.granule })
        #expect(audio[0].granule == 50 * Int64(OggOpusAudio.samplesPerPacket))
        #expect(audio[2].granule == Int64(preSkip) + Int64(totalSamples))

        let info = try #require(OggOpusAudio.info(of: data))
        #expect(abs(info.duration - Double(totalSamples) / 48_000) < 0.001)
    }

    @Test("0.996s 边界：末页 granule 按 pre-skip + 真实总样本精准截尾且每页音频严格递增")
    func tailTrimmingGranule() throws {
        let packets = (0..<51).map { _ in Data(repeating: 1, count: 40) }
        let preSkip: UInt16 = 312
        let totalSamples48k = 47_808
        let data = try #require(OggOpusAudio.encode(
            packets: packets,
            preSkip: preSkip,
            totalSamples48k: totalSamples48k
        ))
        let audio = Array(try parsePages(data).dropFirst(2))
        #expect(audio.count == 2)
        #expect(audio[0].granule == 48_000)
        #expect(audio[1].granule == 48_120)
        #expect(zip(audio, audio.dropFirst()).allSatisfy { $0.granule < $1.granule })
        let info = try #require(OggOpusAudio.info(of: data))
        #expect(abs(info.duration - 0.996) < 0.001)
    }

    @Test("空包列表不产出文件；损坏、截断或非法文件解析返回 nil")
    func rejectsInvalid() throws {
        #expect(OggOpusAudio.encode(packets: [], preSkip: 312) == nil)
        #expect(OggOpusAudio.info(of: Data()) == nil)
        #expect(OggOpusAudio.info(of: Data("OggS".utf8) + Data(count: 60)) == nil)

        let valid = try #require(OggOpusAudio.encode(
            packets: (0..<5).map { _ in Data(repeating: 7, count: 40) },
            preSkip: 312,
            totalSamples48k: 5 * 960
        ))
        var badCRC = valid
        badCRC[badCRC.count - 1] ^= 0xFF
        #expect(OggOpusAudio.info(of: badCRC) == nil)
        #expect(OggOpusAudio.info(of: valid.dropLast(10)) == nil)
        var trailing = valid
        trailing.append(contentsOf: [1, 2, 3])
        #expect(OggOpusAudio.info(of: trailing) == nil)
    }
}
