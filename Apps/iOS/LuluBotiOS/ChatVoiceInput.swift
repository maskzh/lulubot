import LuluBotClient
import LuluBotCore
import LuluBotDesign
import Observation
import SwiftUI
import UIKit

/// 输入框长按说话的手势事件（由 `ComposerUITextView` 的长按手势上报）
enum VoiceHoldEvent {
    case began
    /// 手指是否还在输入框区域内
    case moved(isInside: Bool)
    case ended
}

/// iOS 长按说话：权限、采集与录音浮层状态；时长与取消判定在共享的 `VoiceHold`，识别与写草稿在共享的 `EngineSession.transcribeVoice`
@MainActor
@Observable
final class ChatVoiceInput {
    /// 当前这次按住（nil 为未在录音）
    private(set) var hold: VoiceHold?
    /// 最近的音量（0...1），旧的在前
    private(set) var levels: [Float] = Array(repeating: 0, count: DS.Layout.voiceWaveBarCount)

    @ObservationIgnored private var recorder: VoiceRecorder?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var target: (session: EngineSession, conversationId: String)?

    var isRecording: Bool { hold != nil }

    func handle(_ event: VoiceHoldEvent, session: EngineSession, conversationId: String) {
        switch event {
        case .began: begin(session: session, conversationId: conversationId)
        case .moved(let isInside):
            guard var current = hold, current.isInside != isInside else { return }
            current.move(isInside: isInside)
            hold = current
            UISelectionFeedbackGenerator().selectionChanged()
        case .ended: finish(at: .now)
        }
    }

    private func begin(session: EngineSession, conversationId: String) {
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
            session.toast = L("麦克风权限已关闭，请到「设置」中允许 \(L10n.appName) 使用麦克风", "Microphone access is off. Allow \(L10n.appName) to use the microphone in Settings.")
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
        target = (session, conversationId)
        levels = Array(repeating: 0, count: DS.Layout.voiceWaveBarCount)
        let started = VoiceHold(startedAt: .now)
        hold = started
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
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
        let recorder = recorder
        self.recorder = nil
        guard let target else { return }
        self.target = nil
        guard outcome == .transcribe, let wav = recorder?.stop() else {
            recorder?.cancel()
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task { await target.session.transcribeVoice(wav, into: target.conversationId) }
    }

    private func append(level: Float) {
        guard isRecording else { return }
        levels.removeFirst()
        levels.append(level)
    }
}

/// 录音浮层：悬在输入框上方的玻璃胶囊，显示「正在听…」/「松手取消」、音量波形与倒计时
struct ChatVoiceRecordingHUD: View {
    let voice: ChatVoiceInput

    var body: some View {
        if let hold = voice.hold {
            let isCancelling = !hold.isInside
            HStack(spacing: DS.Spacing.lg) {
                Image(systemName: isCancelling ? "xmark.circle.fill" : "mic.fill")
                    .foregroundStyle(isCancelling ? Color.red : BrandTheme.accent)
                Text(isCancelling ? L("松手取消", "Release to Cancel") : L("正在听…", "Listening…"))
                    .foregroundStyle(isCancelling ? Color.red : Color.primary)
                VoiceLevelWave(levels: voice.levels)
                    .opacity(isCancelling ? 0.3 : 1)
                Text(timerInterval: hold.startedAt...hold.deadline, countsDown: true)
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary)
            }
            .font(.subheadline)
            .padding(.horizontal, DS.Spacing.xxl)
            .frame(height: DS.Control.capsuleHeight)
            .glassEffect(.regular, in: .capsule)
            .accessibilityElement(children: .combine)
        }
    }
}

/// 音量波形：最近若干次音量画成竖条
private struct VoiceLevelWave: View {
    let levels: [Float]

    var body: some View {
        HStack(spacing: DS.Spacing.xxs) {
            ForEach(levels.indices, id: \.self) { index in
                Capsule()
                    .fill(Color.secondary)
                    .frame(
                        width: DS.Layout.voiceWaveBarWidth,
                        height: DS.Layout.voiceWaveMinHeight
                            + CGFloat(levels[index]) * (DS.Layout.voiceWaveMaxHeight - DS.Layout.voiceWaveMinHeight)
                    )
            }
        }
        .frame(height: DS.Layout.voiceWaveMaxHeight)
        .animation(DS.Motion.quick, value: levels)
    }
}

/// 识别中：盖在输入框上的「识别中…」
struct ChatVoiceTranscribingLabel: View {
    var body: some View {
        HStack(spacing: DS.Spacing.sm) {
            ProgressView().controlSize(.small)
            Text(L("识别中…", "Transcribing…"))
                .foregroundStyle(Color.secondary)
        }
        .padding(.leading, DS.Control.composerTextInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .allowsHitTesting(false)
    }
}
