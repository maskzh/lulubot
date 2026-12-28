import AVFoundation
import Foundation
import LuluBotCore

/// 停录后一次性把 16 kHz / 单声道 / 16-bit PCM 编码为 Ogg Opus：优先 16 kHz 直编，失败时重采样到 48 kHz 再编
enum OggOpusEncoder {
    /// Opus 编码码率（bps）
    private static let bitRate = 24_000
    /// 输入 PCM 的采样率（Hz）
    private static let inputSampleRate: Double = 16_000
    /// Opus 编码统一采样率（Hz）
    private static let opusSampleRate: Double = 48_000
    /// 编码失败时使用的默认 pre-skip（48 kHz 样本数）
    private static let fallbackPreSkip = OggOpusAudio.defaultPreSkip
    /// 单次转换输出块的最大包数上限（限制单轮缓冲体积）
    private static let maxChunkPackets = 512
    /// 循环轮数下限（防止异常转换器无限循环）
    private static let minMaxRounds = 64

    /// 编码为完整 Ogg Opus；任一环节失败或校验不通过时返回 nil，由调用方回退 WAV
    static func encode(pcm16: Data) -> Data? {
        guard pcm16.count >= MemoryLayout<Int16>.size else { return nil }
        let frames = pcm16.count / MemoryLayout<Int16>.size
        let totalSamples48k = frames * Int(opusSampleRate / inputSampleRate)
        if let direct = encodePackets(pcm: pcm16, pcmSampleRate: inputSampleRate, opusRate: inputSampleRate, totalSamples48k: totalSamples48k),
           let ogg = finish(packets: direct.packets, preSkip: direct.preSkip, totalSamples48k: totalSamples48k) {
            return ogg
        }
        // 16 kHz 直编失败：自动重采样到 48 kHz 后再编 Opus
        guard let resampled = resampleTo48k(pcm16: pcm16, frames: frames),
              let fallback = encodePackets(pcm: resampled, pcmSampleRate: opusSampleRate, opusRate: opusSampleRate, totalSamples48k: totalSamples48k) else {
            return nil
        }
        return finish(packets: fallback.packets, preSkip: fallback.preSkip, totalSamples48k: totalSamples48k)
    }

    /// 把 PCM 编码为 Opus 包并换算 pre-skip
    private static func encodePackets(
        pcm: Data,
        pcmSampleRate: Double,
        opusRate: Double,
        totalSamples48k: Int
    ) -> (packets: [Data], preSkip: UInt16)? {
        let frames = pcm.count / MemoryLayout<Int16>.size
        guard frames > 0,
              let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: pcmSampleRate, channels: 1, interleaved: true),
              let outputFormat = AVAudioFormat(settings: [
                  AVFormatIDKey: kAudioFormatOpus,
                  AVSampleRateKey: opusRate,
                  AVNumberOfChannelsKey: 1,
                  AVEncoderBitRateKey: bitRate
              ]),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let input = makePCMBuffer(format: inputFormat, pcm: pcm, frames: frames) else {
            return nil
        }
        converter.bitRate = bitRate
        // 每 20 ms 一包；按总时长预估包数并留出收尾包，分批转换时轮数按需放大
        let expectedPackets = totalSamples48k / OggOpusAudio.samplesPerPacket + 1
        let chunkCapacity = AVAudioPacketCount(min(expectedPackets + 2, maxChunkPackets))
        let maxRounds = max(minMaxRounds, expectedPackets + 16)
        let maximumPacketSize = max(converter.maximumOutputPacketSize, 512)
        var packets: [Data] = []
        // inputBlock 只交出整段输入，之后返回 .endOfStream 让转换器把尾部冲刷完
        var supplied = false
        var finished = false
        for _ in 0..<maxRounds {
            let output = AVAudioCompressedBuffer(format: outputFormat, packetCapacity: chunkCapacity, maximumPacketSize: maximumPacketSize)
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { return nil }
            if output.packetCount == 0 {
                finished = true
                break
            }
            guard let descriptions = output.packetDescriptions else { return nil }
            let raw = Data(bytes: output.data, count: Int(output.byteLength))
            for index in 0..<Int(output.packetCount) {
                let description = descriptions[index]
                let start = Int(description.mStartOffset)
                let length = Int(description.mDataByteSize)
                guard start >= 0, length > 0, start + length <= raw.count else { return nil }
                packets.append(raw.subdata(in: start..<start + length))
            }
            if status != .haveData {
                finished = true
                break
            }
        }
        // 轮数耗尽仍未完成时视为失败，绝不返回截断产物
        guard finished, !packets.isEmpty else { return nil }
        let leading = Int(converter.primeInfo.leadingFrames)
        let converted = leading > 0
            ? Int((Double(leading) * opusSampleRate / outputFormat.sampleRate).rounded())
            : Int(fallbackPreSkip)
        let preSkip = UInt16(clamping: converted)
        return (packets, preSkip)
    }

    /// 用 OggOpusAudio 封装并做一次解析自校验
    private static func finish(packets: [Data], preSkip: UInt16, totalSamples48k: Int) -> Data? {
        guard let ogg = OggOpusAudio.encode(
            packets: packets,
            preSkip: preSkip,
            sampleRate: UInt32(inputSampleRate),
            totalSamples48k: totalSamples48k
        ), let info = OggOpusAudio.info(of: ogg), info.duration > 0 else {
            return nil
        }
        return ogg
    }

    /// 把 16 kHz / 16-bit PCM 重采样到 48 kHz
    private static func resampleTo48k(pcm16: Data, frames: Int) -> Data? {
        guard let inputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: inputSampleRate, channels: 1, interleaved: true),
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: opusSampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let input = makePCMBuffer(format: inputFormat, pcm: pcm16, frames: frames) else {
            return nil
        }
        let ratio = opusSampleRate / inputSampleRate
        let outputFrames = AVAudioFrameCount((Double(frames) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outputFrames) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, error == nil, output.frameLength > 0, let channel = output.int16ChannelData?[0] else {
            return nil
        }
        return Data(bytes: channel, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }

    /// 用 16-bit PCM 构造 AVAudioPCMBuffer
    private static func makePCMBuffer(format: AVAudioFormat, pcm: Data, frames: Int) -> AVAudioPCMBuffer? {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let channel = buffer.int16ChannelData?[0] else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            let count = min(frames, pcm.count / MemoryLayout<Int16>.size)
            channel.update(from: base.assumingMemoryBound(to: Int16.self), count: count)
        }
        return buffer
    }
}
