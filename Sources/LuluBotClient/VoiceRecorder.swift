import AVFoundation
import Foundation
import LuluBotCore
import os

/// 麦克风采集（iOS 与 Mac 共用）：AVAudioEngine 取硬件格式 → AVAudioConverter 统一转成 16kHz / 单声道 / 16-bit PCM，结束时封成 WAV。
/// 不假定硬件采样率；iOS 路由变化（插拔耳机）后按新的输入格式重建转换器与采集
public final class VoiceRecorder: @unchecked Sendable {
    /// 每次采集回调的帧数（约 0.1 秒，音量波形随之刷新）
    private static let tapBufferSize: AVAudioFrameCount = 4_096
    /// 音量换算的下限（dBFS），低于它视为静音
    private static let silenceFloorDecibels: Float = -50

    private let engine = AVAudioEngine()
    private let targetFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(WAVAudio.sampleRate),
        channels: AVAudioChannelCount(WAVAudio.channels),
        interleaved: true
    )!
    /// 采集线程写、主线程读，用锁保护
    private let state = OSAllocatedUnfairLock(initialState: Capture())
    private var routeObserver: NSObjectProtocol?

    /// 当前转换器与已采到的 16k PCM
    private struct Capture {
        var converter: AVAudioConverter?
        var pcm = Data()
    }

    /// 每次采集回调的音量（0...1，主线程回调）
    public var onLevel: (@MainActor (Float) -> Void)?

    public init() {}

    /// 麦克风权限：未决定时弹系统授权框，返回是否已允许
    public static func requestPermission() async -> Bool {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return true
        case .denied: return false
        default: return await AVAudioApplication.requestRecordPermission()
        }
        #else
        return await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    /// 是否已经授权（未决定时为 nil）
    public static var isPermissionGranted: Bool? {
        #if os(iOS)
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .denied: false
        default: nil
        }
        #else
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: nil
        default: false
        }
        #endif
    }

    public func start() throws {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        #endif
        state.withLock { $0 = Capture() }
        try installTap()
        engine.prepare()
        try engine.start()
        #if os(iOS)
        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            // 只在换了输入设备时重建（开始录音时切换类别也会发这个通知）
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            let reason = raw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            guard reason == .newDeviceAvailable || reason == .oldDeviceUnavailable || reason == .override else { return }
            self?.restartAfterRouteChange()
        }
        #endif
    }

    /// 停止采集并返回音频（没有采到数据时为 nil）；preferOggOpus 为 true 时优先编成 Ogg Opus，失败静默回退 WAV
    public func stop(preferOggOpus: Bool = false) -> Data? {
        teardown()
        let pcm = state.withLock { $0.pcm }
        return Self.encodeUpload(pcm: pcm, preferOggOpus: preferOggOpus)
    }

    /// 把已采到的 16k PCM 封装为上传音频：preferOggOpus 时优先 Ogg Opus，任一失败静默回退 WAV
    static func encodeUpload(pcm: Data, preferOggOpus: Bool) -> Data? {
        guard !pcm.isEmpty else { return nil }
        if preferOggOpus, let ogg = OggOpusEncoder.encode(pcm16: pcm) {
            return ogg
        }
        return WAVAudio.wav(pcm16: pcm)
    }

    /// 取消：丢弃已采集的数据
    public func cancel() {
        teardown()
        state.withLock { $0.pcm = Data() }
    }

    private func teardown() {
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        routeObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    /// 输入格式变了（换了麦克风）：按新格式重建转换器重新采集，已采到的数据保留
    private func restartAfterRouteChange() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        do {
            try installTap()
            engine.prepare()
            try engine.start()
        } catch {
            // 重启失败就停在这里，松手时按已采到的数据处理
        }
    }

    private func installTap() throws {
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw CocoaError(.featureUnsupported)
        }
        state.withLock { $0.converter = converter }
        engine.inputNode.installTap(onBus: 0, bufferSize: Self.tapBufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.consume(buffer)
        }
    }

    private func consume(_ buffer: AVAudioPCMBuffer) {
        let level = Self.level(of: buffer)
        if let onLevel {
            Task { @MainActor in onLevel(level) }
        }
        guard let converter = state.withLock({ $0.converter }) else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        // inputBlock 每次转换只交出这一块：先给 buffer，再次索取时回 .noDataNow（不是 .endOfStream，转换器保持可继续用）
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let channel = output.int16ChannelData else { return }
        let bytes = Data(bytes: channel[0], count: Int(output.frameLength) * MemoryLayout<Int16>.size)
        state.withLock { $0.pcm.append(bytes) }
    }

    /// 一块音频的音量：RMS 换算成 dBFS 再映射到 0...1
    private static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let count = Int(buffer.frameLength)
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        let rms = (sum / Float(count)).squareRoot()
        let decibels = 20 * log10(max(rms, .leastNonzeroMagnitude))
        return max(0, min(1, (decibels - silenceFloorDecibels) / -silenceFloorDecibels))
    }
}
