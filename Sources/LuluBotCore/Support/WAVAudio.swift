import Foundation

/// 语音识别上传的音频：16kHz / 单声道 / 16-bit 小端 PCM，外加 44 字节 RIFF WAV 头
public enum WAVAudio {
    /// 识别统一用的采样率（Hz）
    public static let sampleRate = 16_000
    /// 声道数（单声道）
    public static let channels = 1
    /// 每个采样的位数
    public static let bitsPerSample = 16
    /// 标准 PCM WAV 头长度（字节）
    public static let headerSize = 44
    /// WAV 头里 PCM 格式的编号
    private static let pcmFormatTag: UInt16 = 1
    /// fmt 子块的长度（PCM 固定 16 字节）
    private static let fmtChunkSize: UInt32 = 16

    /// 每秒的字节数
    public static var byteRate: Int { sampleRate * channels * bitsPerSample / 8 }

    /// 给 16-bit PCM 数据加上 WAV 头
    public static func wav(pcm16 pcm: Data, sampleRate: Int = sampleRate, channels: Int = channels) -> Data {
        let blockAlign = channels * bitsPerSample / 8
        var data = Data(capacity: headerSize + pcm.count)
        data.append(contentsOf: Array("RIFF".utf8))
        data.appendLE(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        data.appendLE(fmtChunkSize)
        data.appendLE(pcmFormatTag)
        data.appendLE(UInt16(channels))
        data.appendLE(UInt32(sampleRate))
        data.appendLE(UInt32(sampleRate * blockAlign))
        data.appendLE(UInt16(blockAlign))
        data.appendLE(UInt16(bitsPerSample))
        data.append(contentsOf: Array("data".utf8))
        data.appendLE(UInt32(pcm.count))
        data.append(pcm)
        return data
    }

    /// 解析出的 WAV 基本信息
    public struct Info: Equatable, Sendable {
        public let sampleRate: Int
        public let channels: Int
        public let bitsPerSample: Int
        /// PCM 数据字节数
        public let dataSize: Int

        /// 时长（秒）
        public var duration: Double {
            let bytesPerSecond = sampleRate * channels * bitsPerSample / 8
            return bytesPerSecond > 0 ? Double(dataSize) / Double(bytesPerSecond) : 0
        }
    }

    /// 解析 PCM WAV 头（按子块查找 fmt / data，兼容带 LIST 等附加子块的文件）；不是 PCM WAV 时返回 nil
    public static func info(of data: Data) -> Info? {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize,
              String(decoding: bytes[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: bytes[8..<12], as: UTF8.self) == "WAVE" else { return nil }
        var offset = 12
        var format: (tag: Int, channels: Int, sampleRate: Int, bits: Int)?
        while offset + 8 <= bytes.count {
            let id = String(decoding: bytes[offset..<offset + 4], as: UTF8.self)
            let size = Int(bytes.readLE32(at: offset + 4))
            let body = offset + 8
            if id == "fmt ", size >= Int(fmtChunkSize), body + size <= bytes.count {
                format = (
                    Int(bytes.readLE16(at: body)),
                    Int(bytes.readLE16(at: body + 2)),
                    Int(bytes.readLE32(at: body + 4)),
                    Int(bytes.readLE16(at: body + 14))
                )
            } else if id == "data", let format, format.tag == Int(pcmFormatTag) {
                return Info(sampleRate: format.sampleRate, channels: format.channels, bitsPerSample: format.bits, dataSize: min(size, bytes.count - body))
            }
            // 子块按偶数字节对齐
            offset = body + size + (size & 1)
        }
        return nil
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

private extension [UInt8] {
    func readLE16(at index: Int) -> UInt16 {
        UInt16(self[index]) | UInt16(self[index + 1]) << 8
    }

    func readLE32(at index: Int) -> UInt32 {
        UInt32(self[index]) | UInt32(self[index + 1]) << 8 | UInt32(self[index + 2]) << 16 | UInt32(self[index + 3]) << 24
    }
}
