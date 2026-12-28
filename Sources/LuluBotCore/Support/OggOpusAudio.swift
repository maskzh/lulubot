import Foundation

/// 纯 Swift 的 Ogg Opus 封装与轻量解析（RFC 3533 Ogg 分页 + RFC 7845 OpusHead / OpusTags），不依赖 AVFoundation。
public enum OggOpusAudio {
    /// 逻辑流序列号（固定值，单流文件足够区分）
    public static let streamSerial: UInt32 = 0x4C75_6C75
    /// OpusHead 声道数（语音统一单声道）
    public static let channels: UInt8 = 1
    /// OpusHead 里声明的原始输入采样率（Hz）
    public static let inputSampleRate: UInt32 = 16_000
    /// Opus granule 换算与编码统一使用的采样率（Hz）
    public static let opusSampleRate = 48_000
    /// 拿不到编码器 pre-skip 时的默认丢弃前导样本数（48 kHz 下 6.5 ms）
    public static let defaultPreSkip: UInt16 = 312
    /// 每个 20 ms Opus 包在 48 kHz 下的样本数
    public static let samplesPerPacket = 960
    /// 每个音频页最多装载的 Opus 包数（约 1 秒）
    public static let packetsPerPage = 50
    /// 单页段表最多容纳的 lacing 条目数（Ogg 协议上限 255）
    public static let maxSegmentsPerPage = 255
    /// OpusTags 里写入的编码器厂商名
    public static let vendor = "LuluBot"

    /// 页头类型：BOS（逻辑流首页）
    private static let flagBOS: UInt8 = 0x02
    /// 页头类型：EOS（逻辑流末页）
    private static let flagEOS: UInt8 = 0x04
    /// Ogg 页固定头长度（不含段表，字节）
    private static let pageHeaderSize = 27
    /// OpusHead 基础长度（字节）
    private static let opusHeadSize = 19
    /// OpusHead 版本号（高 4 位主号为 0，低 4 位为 1）
    private static let opusHeadVersion: UInt8 = 1
    /// Ogg 页校验 CRC32 多项式（MSB 优先，不做位反转）
    private static let crcPolynomial: UInt32 = 0x04C1_1DB7
    /// Ogg CRC32 查表
    private static let crcTable: [UInt32] = (0..<256).map { value -> UInt32 in
        var remainder = UInt32(value) << 24
        for _ in 0..<8 {
            remainder = remainder & 0x8000_0000 != 0 ? (remainder << 1) ^ crcPolynomial : remainder << 1
        }
        return remainder
    }

    /// 解析出的 Ogg Opus 基本信息
    public struct Info: Equatable, Sendable {
        public let channels: Int
        public let preSkip: Int
        public let inputSampleRate: Int
        /// 末页 granule position（48 kHz 累计样本数，含 pre-skip）
        public let granule: Int64
        public let pageCount: Int

        /// 音频时长（秒），granule 始终按 48 kHz 换算
        public var duration: Double {
            let samples = granule - Int64(preSkip)
            return samples > 0 ? Double(samples) / Double(OggOpusAudio.opusSampleRate) : 0
        }
    }

    /// 计算 Ogg CRC32（多项式 0x04C11DB7，初值 0，末尾不异或）
    public static func crc32(_ data: Data) -> UInt32 {
        crc32(bytes: [UInt8](data)[...])
    }

    private static func crc32(bytes: ArraySlice<UInt8>) -> UInt32 {
        var crc: UInt32 = 0
        for byte in bytes {
            crc = (crc << 8) ^ crcTable[Int((crc >> 24) ^ UInt32(byte))]
        }
        return crc
    }

    /// 把已编码的 Opus 包封装为完整 Ogg Opus 文件；无包时返回 nil
    /// - Parameters:
    ///   - packets: 每个 20 ms Opus 包（960 个 48 kHz 样本）的原始字节
    ///   - preSkip: OpusHead 中声明的 pre-skip（48 kHz 样本数）
    ///   - sampleRate: 写入 OpusHead 的原始输入采样率
    ///   - totalSamples48k: 真实音频总样本数（48 kHz 口径），用于末页精准截尾；nil 时按包数估算
    public static func encode(
        packets: [Data],
        preSkip: UInt16,
        sampleRate: UInt32 = inputSampleRate,
        totalSamples48k: Int? = nil
    ) -> Data? {
        guard !packets.isEmpty else { return nil }

        // 先按每页约 1 秒且不超过段表上限分组，便于确定哪一页是末页
        var groups: [[Data]] = []
        var current: [Data] = []
        var segmentCount = 0
        for packet in packets {
            let count = lacing(for: packet.count).count
            guard count <= maxSegmentsPerPage else { return nil }
            if !current.isEmpty, current.count >= packetsPerPage || segmentCount + count > maxSegmentsPerPage {
                groups.append(current)
                current = []
                segmentCount = 0
            }
            current.append(packet)
            segmentCount += count
        }
        if !current.isEmpty { groups.append(current) }

        var output = Data()
        // 第 0 页：BOS + OpusHead
        output.append(makePage(
            headerType: flagBOS,
            granule: 0,
            sequence: 0,
            segments: [UInt8(opusHeadSize)],
            payload: opusHeadPayload(preSkip: preSkip, sampleRate: sampleRate)
        ))
        // 第 1 页：OpusTags
        let tags = opusTagsPayload()
        output.append(makePage(
            headerType: 0,
            granule: 0,
            sequence: 1,
            segments: lacing(for: tags.count),
            payload: tags
        ))

        var sequence: UInt32 = 2
        var cumulative = 0
        for (index, group) in groups.enumerated() {
            var segments: [UInt8] = []
            var payload: [UInt8] = []
            for packet in group {
                segments.append(contentsOf: lacing(for: packet.count))
                payload.append(contentsOf: packet)
            }
            let previousGranule = Int64(cumulative)
            cumulative += group.count * samplesPerPacket
            let isLast = index == groups.count - 1
            let granule: Int64
            if isLast, let totalSamples48k {
                // RFC 7845：解码样本已含 pre-skip，末页按 pre-skip + 真实总样本截尾且不低于上一页
                let target = Int64(preSkip) + Int64(max(0, totalSamples48k))
                granule = max(previousGranule, min(Int64(cumulative), target))
            } else {
                granule = Int64(cumulative)
            }
            output.append(makePage(
                headerType: isLast ? flagEOS : 0,
                granule: granule,
                sequence: sequence,
                segments: segments,
                payload: payload
            ))
            sequence += 1
        }
        return output
    }

    /// 轻量解析 Ogg Opus 文件；结构、版本、页边界或 CRC 不合法时返回 nil
    public static func info(of data: Data) -> Info? {
        let bytes = [UInt8](data)
        var offset = 0
        var pageIndex = 0
        var channels = 0
        var preSkip = 0
        var sampleRate = 0
        var lastGranule: Int64 = 0
        while offset < bytes.count {
            guard let page = parsePage(bytes, at: offset) else { return nil }
            if pageIndex == 0 {
                guard page.headerType & flagBOS != 0 else { return nil }
                let start = page.payloadStart
                guard page.end - start >= opusHeadSize,
                      String(decoding: bytes[start..<start + 8], as: UTF8.self) == "OpusHead",
                      bytes[start + 8] >> 4 == 0 else { return nil }
                channels = Int(bytes[start + 9])
                guard channels == 1 || channels == 2 else { return nil }
                preSkip = Int(bytes.readLE16(at: start + 10))
                sampleRate = Int(bytes.readLE32(at: start + 12))
            }
            lastGranule = page.granule
            offset = page.end
            pageIndex += 1
        }
        guard pageIndex >= 2, lastGranule >= 0, lastGranule >= Int64(preSkip) else { return nil }
        return Info(
            channels: channels,
            preSkip: preSkip,
            inputSampleRate: sampleRate,
            granule: lastGranule,
            pageCount: pageIndex
        )
    }

    /// 生成 OpusHead（19 字节，version=1、mapping_family=0）
    private static func opusHeadPayload(preSkip: UInt16, sampleRate: UInt32) -> [UInt8] {
        var payload = Array("OpusHead".utf8)
        payload.append(opusHeadVersion)
        payload.append(channels)
        payload.appendLE(preSkip)
        payload.appendLE(sampleRate)
        payload.appendLE(UInt16(0)) // output gain = 0 dB
        payload.append(0) // channel mapping family 0
        return payload
    }

    /// 生成 OpusTags（vendor = "LuluBot"，0 条 user comments）
    private static func opusTagsPayload() -> [UInt8] {
        let vendorBytes = Array(vendor.utf8)
        var payload = Array("OpusTags".utf8)
        payload.appendLE(UInt32(vendorBytes.count))
        payload.append(contentsOf: vendorBytes)
        payload.appendLE(UInt32(0))
        return payload
    }

    /// 按 Ogg lacing 规则拆分包长度：≥255 拆成多个 255 加余数，恰好 255 倍数补 0
    static func lacing(for length: Int) -> [UInt8] {
        var values = [UInt8](repeating: 255, count: length / 255)
        values.append(UInt8(length % 255))
        return values
    }

    /// 拼装单个 Ogg 页并回填 CRC
    private static func makePage(
        headerType: UInt8,
        granule: Int64,
        sequence: UInt32,
        segments: [UInt8],
        payload: [UInt8]
    ) -> Data {
        var page = [UInt8]()
        page.reserveCapacity(pageHeaderSize + segments.count + payload.count)
        page.append(contentsOf: Array("OggS".utf8))
        page.append(0) // Ogg 页版本
        page.append(headerType)
        page.appendLE(UInt64(bitPattern: granule))
        page.appendLE(streamSerial)
        page.appendLE(sequence)
        page.append(contentsOf: [0, 0, 0, 0]) // CRC 占位，计算时按 0 参与
        page.append(UInt8(segments.count))
        page.append(contentsOf: segments)
        page.append(contentsOf: payload)
        let crc = crc32(bytes: page[...])
        page[22] = UInt8(crc & 0xFF)
        page[23] = UInt8((crc >> 8) & 0xFF)
        page[24] = UInt8((crc >> 16) & 0xFF)
        page[25] = UInt8((crc >> 24) & 0xFF)
        return Data(page)
    }

    /// 单个 Ogg 页的解析结果
    private struct Page {
        let headerType: UInt8
        let granule: Int64
        let payloadStart: Int
        let end: Int
    }

    /// 解析 offset 处单个 Ogg 页并校验段表边界与 CRC
    private static func parsePage(_ bytes: [UInt8], at offset: Int) -> Page? {
        guard offset + pageHeaderSize <= bytes.count,
              bytes[offset..<offset + 4].elementsEqual(Array("OggS".utf8)),
              bytes[offset + 4] == 0 else { return nil }
        let segmentCount = Int(bytes[offset + 26])
        let headerEnd = offset + pageHeaderSize + segmentCount
        guard headerEnd <= bytes.count else { return nil }
        var payloadLength = 0
        for index in offset + pageHeaderSize..<headerEnd {
            payloadLength += Int(bytes[index])
        }
        guard headerEnd + payloadLength <= bytes.count else { return nil }
        let end = headerEnd + payloadLength
        let stored = bytes.readLE32(at: offset + 22)
        var pageBytes = bytes[offset..<end]
        // CRC 字段本身按 0 参与计算
        for index in 22..<26 {
            pageBytes[pageBytes.startIndex + index] = 0
        }
        guard crc32(bytes: pageBytes) == stored else { return nil }
        let granule = Int64(bitPattern: bytes.readLE64(at: offset + 6))
        return Page(headerType: bytes[offset + 5], granule: granule, payloadStart: headerEnd, end: end)
    }
}

private extension [UInt8] {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func readLE16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func readLE32(at index: Int) -> UInt32 {
        UInt32(self[index]) | UInt32(self[index + 1]) << 8 | UInt32(self[index + 2]) << 16 | UInt32(self[index + 3]) << 24
    }

    func readLE64(at index: Int) -> UInt64 {
        (0..<8).reduce(UInt64(0)) { result, offset in
            result | UInt64(self[index + offset]) << (UInt64(offset) * 8)
        }
    }
}
