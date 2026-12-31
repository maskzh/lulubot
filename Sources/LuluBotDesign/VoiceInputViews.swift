import LuluBotCore
import SwiftUI

/// 语音按钮（iOS 与 Mac 共用）：空闲时为纯话筒图标，点一下开始录音；录音中变成红底脉冲话筒，再点一下结束并识别
public struct VoiceToggleButton: View {
    let size: CGFloat
    let isRecording: Bool
    let action: () -> Void

    public init(size: CGFloat, isRecording: Bool, action: @escaping () -> Void) {
        self.size = size
        self.isRecording = isRecording
        self.action = action
    }

    public var body: some View {
        if isRecording {
            Button(action: action) {
                Image(systemName: "mic.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .symbolEffect(.pulse, isActive: true)
                    .frame(width: size, height: size)
                    .background(DS.StatusColor.recording, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("结束录音", "Stop Recording"))
            .help(L("点一下结束并识别", "Click to stop and transcribe"))
        } else {
            Button(action: action) {
                Image(systemName: "mic")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(width: size, height: size)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("语音输入", "Dictate"))
            .help(L("点一下开始说话，再点一下结束", "Click to start dictating, click again to stop"))
        }
    }
}

/// 录音浮层：悬在输入框上方的玻璃胶囊，显示「正在听…」/「松手取消」、音量波形与倒计时；
/// 传入 onCancel 时右侧带 ✕ 按钮（点按录音时用来丢弃这段录音，Mac 上 Esc 同效）
public struct VoiceRecordingHUD: View {
    let hold: VoiceHold?
    let levels: [Float]
    let onCancel: (() -> Void)?

    public init(hold: VoiceHold?, levels: [Float], onCancel: (() -> Void)? = nil) {
        self.hold = hold
        self.levels = levels
        self.onCancel = onCancel
    }

    public var body: some View {
        if let hold {
            let isCancelling = hold.zone == .cancel
            let iconName: String = switch hold.zone {
            case .cancel: "xmark.circle.fill"
            case .transcribe where onCancel == nil: "text.bubble.fill"
            case .send, .transcribe: "mic.fill"
            }
            let statusText: String = switch hold.zone {
            case .cancel: L("松手取消", "Release to Cancel")
            case .send: L("松手发送", "Release to Send")
            case .transcribe: onCancel == nil ? L("松手编辑", "Release to Edit") : L("正在听…", "Listening…")
            }
            HStack(spacing: DS.Spacing.lg) {
                Image(systemName: iconName)
                    .foregroundStyle(isCancelling ? DS.StatusColor.destructive : BrandTheme.accent)
                Text(statusText)
                    .foregroundStyle(isCancelling ? DS.StatusColor.destructive : Color.primary)
                VoiceLevelWave(levels: levels)
                    .opacity(isCancelling ? 0.3 : 1)
                Text(timerInterval: hold.startedAt...hold.deadline, countsDown: true)
                    .monospacedDigit()
                    .foregroundStyle(Color.secondary)
                if let onCancel {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(L("取消录音", "Cancel Recording"))
                    .help(L("取消录音（Esc）", "Cancel Recording (Esc)"))
                }
            }
            .font(.subheadline)
            .padding(.horizontal, DS.Spacing.xxl)
            .frame(height: DS.Control.capsuleHeight)
            .floatingNoticeGlass(in: Capsule())
            .fixedSize()
            .accessibilityElement(children: .contain)
            .transition(Self.transition)
        }
    }

    /// 出现与消失：原地淡入淡出并轻微缩放，不位移
    public static let transition: AnyTransition = .opacity.combined(with: .scale(scale: 0.92))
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

/// 语音识别中提示（Mac 与 iOS 共用）：盖在输入框内显示转圈与「识别中…」
public struct VoiceTranscribingLabel: View {
    public init() {}

    public var body: some View {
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
