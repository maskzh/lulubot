import LuluBotClient
import LuluBotCore
import LuluBotDesign
import SwiftUI
import UIKit

extension VoiceInputController {
    /// iOS 语音输入：开始录音、移出输入框、结束识别时给触感反馈
    static func makeForIOS() -> VoiceInputController {
        let controller = VoiceInputController(levelCount: DS.Layout.voiceWaveBarCount)
        controller.onFeedback = { feedback in
            switch feedback {
            case .began: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            case .movedAcrossEdge: UISelectionFeedbackGenerator().selectionChanged()
            case .willTranscribe: UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
        }
        return controller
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

/// 录音浮层宿主内容：点按录音带 ✕ 取消；按住说话靠拖出松手取消，不显示 ✕
struct ChatVoiceHUDHostView: View {
    let voice: VoiceInputController

    var body: some View {
        VStack {
            if voice.isRecording {
                VoiceRecordingHUD(hold: voice.hold, levels: voice.levels, onCancel: voice.isTapRecording ? { voice.cancel() } : nil)
            }
        }
        .padding(.bottom, DS.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(DS.Motion.quick, value: voice.isRecording)
    }
}
