import AVFoundation
import Foundation

/// 麦克风录音器：输出 16kHz 16-bit 单声道 PCM WAV，直连 DeepSeek /v1/tools/asr
@MainActor
final class AudioRecorder {
    /// 录音采样率（Hz，满足语音识别标准且文件体积小）
    private static let sampleRate: Double = 16_000
    /// 量化位深（16-bit PCM，匹配 DeepSeek ASR 规范）
    private static let bitDepth: Int = 16

    private var recorder: AVAudioRecorder?
    private(set) var currentFileURL: URL?
    var isRecording: Bool { recorder?.isRecording ?? false }

    func startRecording() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("botdock-voice-\(UUID().uuidString.prefix(8)).wav")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: Self.bitDepth,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]

        let audioRecorder = try AVAudioRecorder(url: tempURL, settings: settings)
        audioRecorder.prepareToRecord()
        guard audioRecorder.record() else {
            throw NSError(
                domain: "BotDock.AudioRecorder",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无法启动麦克风录音，请确认已授予麦克风权限"]
            )
        }
        self.recorder = audioRecorder
        self.currentFileURL = tempURL
    }

    func stopRecording() -> URL? {
        recorder?.stop()
        recorder = nil
        let url = currentFileURL
        currentFileURL = nil
        return url
    }
}
