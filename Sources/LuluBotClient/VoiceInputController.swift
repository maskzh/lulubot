import Foundation
import LuluBotCore
import Observation

/// 语音输入（iOS 与 Mac 共用）：波形按钮点一下开始、再点一下结束；iOS 输入框另有按住说话。权限、采集与录音浮层状态在这里；时长与取消判定在 `VoiceHold`，识别与写草稿在 `EngineSession.transcribeVoice`
@MainActor
@Observable
public final class VoiceInputController {
    /// 需要给用户反馈的时刻（iOS 用来触发震动，Mac 不处理）
    public enum Feedback: Sendable {
        case began
        case movedAcrossEdge
        case willTranscribe
    }

    /// 当前这次按住（nil 为未在录音）
    public private(set) var hold: VoiceHold?
    /// 最近的音量（0...1），旧的在前
    public private(set) var levels: [Float]
    /// 这次录音是否由点按波形按钮开始（点按录音可点 ✕ 取消；按住说话靠移出松手取消）
    public private(set) var isTapRecording = false

    /// 反馈回调（主线程）
    @ObservationIgnored public var onFeedback: ((Feedback) -> Void)?
    @ObservationIgnored private var recorder: VoiceRecorder?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var target: (session: EngineSession, conversationId: String, onSend: (@MainActor () async -> Void)?)?
    /// 音量条数量
    @ObservationIgnored private let levelCount: Int

    public init(levelCount: Int) {
        self.levelCount = levelCount
        levels = Array(repeating: 0, count: levelCount)
    }

    public var isRecording: Bool { hold != nil }

    /// 是否正在为这个会话录音
    public func isRecording(_ conversationId: String) -> Bool {
        hold != nil && target?.conversationId == conversationId
    }

    /// 点击波形按钮：未录音时开始，正在录这个会话时结束并识别；正在录别的会话时先作废那一段
    public func toggle(session: EngineSession, conversationId: String) {
        if isRecording(conversationId) {
            finish(at: .now)
            return
        }
        if isRecording { cancel() }
        begin(session: session, conversationId: conversationId, initialZone: .transcribe, onSend: nil)
        isTapRecording = isRecording
    }

    /// 放弃当前录音，不识别
    public func cancel() {
        deadlineTask?.cancel()
        deadlineTask = nil
        recorder?.cancel()
        recorder = nil
        hold = nil
        target = nil
        isTapRecording = false
    }

    public func handle(
        _ event: VoiceHoldEvent,
        session: EngineSession,
        conversationId: String,
        onSend: (@MainActor () async -> Void)? = nil
    ) {
        switch event {
        case .began:
            begin(session: session, conversationId: conversationId, initialZone: onSend != nil ? .send : .transcribe, onSend: onSend)
            isTapRecording = false
        case .moved(let zone):
            guard var current = hold, current.zone != zone else { return }
            current.move(to: zone)
            hold = current
            onFeedback?(.movedAcrossEdge)
        case .ended: finish(at: .now)
        }
    }

    private func begin(
        session: EngineSession,
        conversationId: String,
        initialZone: VoiceHold.Zone,
        onSend: (@MainActor () async -> Void)?
    ) {
        guard hold == nil else { return }
        // 未配置密钥时不启动录音、不请求麦克风权限，只提示去 Mac 设置
        guard session.canTranscribeVoice else {
            session.toast = EngineSession.speechRecognitionUnavailableMessage
            return
        }
        switch VoiceRecorder.isPermissionGranted {
        case nil:
            // 首次使用：只弹授权框，这次按住不录音
            Task { _ = await VoiceRecorder.requestPermission() }
            return
        case false?:
            session.toast = Self.permissionDeniedMessage
            return
        case true?:
            break
        }
        let recorder = VoiceRecorder()
        recorder.onLevel = { [weak self] level in self?.append(level: level) }
        do {
            try recorder.start()
        } catch {
            recorder.cancel()
            session.toast = L("无法开始录音：\(error.localizedDescription)", "Couldn't start recording: \(error.localizedDescription)")
            return
        }
        self.recorder = recorder
        target = (session, conversationId, onSend)
        levels = Array(repeating: 0, count: levelCount)
        let started = VoiceHold(startedAt: .now, initialZone: initialZone)
        hold = started
        onFeedback?(.began)
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(VoiceHold.maximumDuration))
            guard !Task.isCancelled else { return }
            self?.finish(at: started.deadline)
        }
    }

    private func finish(at date: Date) {
        guard var current = hold, let outcome = current.finish(at: date) else { return }
        deadlineTask?.cancel()
        deadlineTask = nil
        hold = nil
        isTapRecording = false
        let recorder = recorder
        self.recorder = nil
        guard let target else { return }
        self.target = nil
        guard outcome == .transcribe || outcome == .send, let wav = recorder?.stop(preferOggOpus: target.session.canSendOggOpus) else {
            recorder?.cancel()
            return
        }
        onFeedback?(.willTranscribe)
        let shouldSend = outcome == .send
        Task {
            let ok = await target.session.transcribeVoice(wav, into: target.conversationId)
            if ok, shouldSend {
                await target.onSend?()
            }
        }
    }

    private func append(level: Float) {
        guard isRecording else { return }
        levels.removeFirst()
        levels.append(level)
    }

    /// 麦克风权限被关时的提示（各平台设置入口不同）
    private static var permissionDeniedMessage: String {
        #if os(iOS)
        L("麦克风权限已关闭，请到「设置」中允许 \(L10n.appName) 使用麦克风", "Microphone access is off. Allow \(L10n.appName) to use the microphone in Settings.")
        #else
        L(
            "麦克风权限已关闭，请到「系统设置 → 隐私与安全性 → 麦克风」允许 \(L10n.appName)",
            "Microphone access is off. Allow \(L10n.appName) in System Settings → Privacy & Security → Microphone."
        )
        #endif
    }
}
