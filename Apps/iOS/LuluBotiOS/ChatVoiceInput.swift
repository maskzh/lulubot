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

/// 录音浮层宿主内容：点按录音仅显示波形胶囊与 ✕ 取消；长按说话显示波形胶囊 + 微信式左右圆形滑选目标（左取消 / 右转文字）
struct ChatVoiceHUDHostView: View {
    /// 浮层宿主固定高度：需容纳波形胶囊与下方长按滑选圆钮（含选中放大态）
    static let hostHeight: CGFloat = 140
    /// 长按滑选目标圆钮的默认直径
    private static let holdTargetSize: CGFloat = 52
    /// 长按滑选目标圆钮选中时的放大比例
    private static let holdTargetActiveScale: CGFloat = 1.18
    /// 长按滑选左右圆钮距屏幕边缘的水平内边距
    private static let holdTargetHorizontalInset: CGFloat = 48

    let voice: VoiceInputController

    var body: some View {
        VStack(spacing: DS.Spacing.lg) {
            if voice.isRecording {
                VoiceRecordingHUD(
                    hold: voice.hold,
                    levels: voice.levels,
                    onCancel: voice.isTapRecording ? { voice.cancel() } : nil
                )
                if !voice.isTapRecording {
                    HStack {
                        VoiceHoldTargetBadge(
                            isActive: voice.hold?.zone == .cancel,
                            activeColor: .red,
                            size: Self.holdTargetSize,
                            activeScale: Self.holdTargetActiveScale,
                            accessibilityLabel: L("取消录音", "Cancel Recording")
                        ) {
                            Image(systemName: "xmark")
                                .font(.title3.weight(.semibold))
                        }
                        Spacer()
                        VoiceHoldTargetBadge(
                            isActive: voice.hold?.zone == .transcribe,
                            activeColor: BrandTheme.accent,
                            size: Self.holdTargetSize,
                            activeScale: Self.holdTargetActiveScale,
                            accessibilityLabel: L("转文字", "Transcribe to Draft")
                        ) {
                            Text(L("文", "Aa"))
                                .font(.title3.weight(.semibold))
                        }
                    }
                    .padding(.horizontal, Self.holdTargetHorizontalInset)
                    .transition(VoiceRecordingHUD.transition)
                }
            }
        }
        .padding(.bottom, DS.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(DS.Motion.quick, value: voice.isRecording)
    }
}

/// 长按说话的滑选目标圆钮（取消 / 转文字）：未选中为玻璃圆，滑入后高亮并放大
private struct VoiceHoldTargetBadge<Content: View>: View {
    let isActive: Bool
    let activeColor: Color
    let size: CGFloat
    let activeScale: CGFloat
    let accessibilityLabel: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        Group {
            if isActive {
                content()
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(activeColor, in: Circle())
            } else {
                content()
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .glassEffect(.regular, in: .circle)
            }
        }
        .scaleEffect(isActive ? activeScale : 1)
        .animation(DS.Motion.quick, value: isActive)
        .accessibilityLabel(accessibilityLabel)
    }
}
