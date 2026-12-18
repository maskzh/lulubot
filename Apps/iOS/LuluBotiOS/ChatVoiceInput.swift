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

/// 点按录音浮层宿主内容：仅在点按话筒录音时展示波形胶囊与 ✕ 取消
struct ChatVoiceHUDHostView: View {
    let voice: VoiceInputController

    var body: some View {
        VStack {
            if voice.isRecording && voice.isTapRecording {
                VoiceRecordingHUD(hold: voice.hold, levels: voice.levels) {
                    voice.cancel()
                }
            }
        }
        .padding(.bottom, DS.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(DS.Motion.quick, value: voice.isRecording && voice.isTapRecording)
    }
}

/// 长按说话全屏沉浸式浮层（微信风格）：渐变暗色遮罩 + 居中大号波形气泡 + 左右大圆滑选钮（取消 / 转文字）+ 底部弧形发送底座
struct ChatVoiceHoldOverlayView: View {
    /// 语音气泡宽度（发送/转文字态）
    private static let bubbleWidth: CGFloat = 204
    /// 语音气泡宽度（取消态略微收紧，强化警告聚焦）
    private static let bubbleCancelWidth: CGFloat = 168
    /// 语音气泡高度
    private static let bubbleHeight: CGFloat = 96
    /// 语音气泡圆角
    private static let bubbleCornerRadius: CGFloat = 24
    /// 气泡底部小三角尺寸
    private static let bubbleTailWidth: CGFloat = 16
    private static let bubbleTailHeight: CGFloat = 9
    /// 波形竖条宽度
    private static let waveBarWidth: CGFloat = 3.5
    /// 波形竖条最小高度
    private static let waveMinHeight: CGFloat = 6
    /// 波形竖条最大高度
    private static let waveMaxHeight: CGFloat = 34
    /// 左右圆形滑选按钮直径
    private static let actionButtonSize: CGFloat = 66
    /// 左右圆形滑选按钮选中时的放大比例
    private static let actionActiveScale: CGFloat = 1.18
    /// 左右圆形滑选按钮水平内边距
    private static let actionHorizontalInset: CGFloat = 42
    /// 左右圆形滑选按钮未选中时的微倾角度（顺应拇指上滑弧线）
    private static let actionTiltDegrees: Double = 8
    /// 底部弧形底座高度（含底部安全区）
    private static let bottomArcHeight: CGFloat = 136
    /// 底部弧形顶部凸起高度
    private static let bottomArcCurveRise: CGFloat = 34
    /// 气泡与下方圆钮区之间的间距
    private static let bubbleToActionsSpacing: CGFloat = 56
    /// 圆钮区与底部弧形底座之间的间距
    private static let actionsToArcSpacing: CGFloat = 20

    let voice: VoiceInputController

    private var isActive: Bool { voice.isRecording && !voice.isTapRecording }
    private var zone: VoiceHold.Zone { voice.hold?.zone ?? .send }

    var body: some View {
        ZStack {
            if isActive, let hold = voice.hold {
                backdrop
                    .transition(.opacity)

                VStack(spacing: 0) {
                    Spacer()

                    voiceBubble(hold: hold)
                        .padding(.bottom, Self.bubbleToActionsSpacing)
                        .transition(.scale(scale: 0.88).combined(with: .opacity))

                    actionTargetsRow
                        .padding(.horizontal, Self.actionHorizontalInset)
                        .padding(.bottom, Self.actionsToArcSpacing)
                        .transition(.move(edge: .bottom).combined(with: .opacity))

                    bottomSendArc
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isActive)
        .animation(.spring(response: 0.24, dampingFraction: 0.78), value: zone)
    }

    /// 全屏柔暗渐变遮罩：上方轻、底部深，把注意力聚焦在录音交互上
    private var backdrop: some View {
        LinearGradient(
            stops: [
                .init(color: Color.black.opacity(0.14), location: 0.0),
                .init(color: Color.black.opacity(0.46), location: 0.45),
                .init(color: Color.black.opacity(0.76), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    /// 居中大号语音气泡：随滑选区域切换背景色、宽度与波形颜色
    private func voiceBubble(hold: VoiceHold) -> some View {
        let isCancel = zone == .cancel
        let isTranscribe = zone == .transcribe
        let width = isCancel ? Self.bubbleCancelWidth : Self.bubbleWidth
        let bubbleFill: Color = switch zone {
        case .send: BrandTheme.accent
        case .cancel: Color(red: 0.92, green: 0.27, blue: 0.24)
        case .transcribe: Color.white.opacity(0.95)
        }
        let barColor: Color = isTranscribe ? BrandTheme.accent : .white
        let timerColor: Color = isTranscribe ? Color.black.opacity(0.5) : Color.white.opacity(0.75)

        return VStack(spacing: 0) {
            VStack(spacing: DS.Spacing.sm) {
                HoldVoiceWaveView(
                    levels: voice.levels,
                    barColor: barColor,
                    barWidth: Self.waveBarWidth,
                    minHeight: Self.waveMinHeight,
                    maxHeight: Self.waveMaxHeight,
                    dimmed: isCancel
                )
                Text(timerInterval: hold.startedAt...hold.deadline, countsDown: true)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(timerColor)
            }
            .frame(width: width, height: Self.bubbleHeight)
            .background(bubbleFill, in: RoundedRectangle(cornerRadius: Self.bubbleCornerRadius, style: .continuous))
            .shadow(color: bubbleFill.opacity(0.32), radius: 20, y: 8)

            VoiceBubbleTail()
                .fill(bubbleFill)
                .frame(width: Self.bubbleTailWidth, height: Self.bubbleTailHeight)
                .offset(y: -1)
        }
    }

    /// 微信式左右大圆滑选目标：左取消（✕）、右转文字（文）
    private var actionTargetsRow: some View {
        HStack(alignment: .bottom) {
            HoldActionCircle(
                isActive: zone == .cancel,
                activeFill: Color(red: 0.92, green: 0.27, blue: 0.24),
                activeForeground: .white,
                activeShadow: Color.red.opacity(0.42),
                size: Self.actionButtonSize,
                activeScale: Self.actionActiveScale,
                tiltDegrees: zone == .cancel ? 0 : -Self.actionTiltDegrees,
                hint: zone == .cancel ? L("松手取消", "Release to Cancel") : L("取消", "Cancel")
            ) {
                Image(systemName: "xmark")
                    .font(.title2.weight(.semibold))
            }

            Spacer()

            HoldActionCircle(
                isActive: zone == .transcribe,
                activeFill: .white,
                activeForeground: .black,
                activeShadow: Color.white.opacity(0.28),
                size: Self.actionButtonSize,
                activeScale: Self.actionActiveScale,
                tiltDegrees: zone == .transcribe ? 0 : Self.actionTiltDegrees,
                hint: zone == .transcribe ? L("松手转文字", "Release for Text") : L("转文字", "Text")
            ) {
                Text(L("文", "Aa"))
                    .font(.title2.weight(.bold))
            }
        }
    }

    /// 底部大弧形「按住说话 / 松开发送」底座：在发送区时亮起高光，滑出后暗下退居次要
    private var bottomSendArc: some View {
        let isSend = zone == .send
        return VStack(spacing: DS.Spacing.md) {
            Text(L("松开发送", "Release to Send"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.white.opacity(isSend ? 0.92 : 0))

            ZStack(alignment: .top) {
                VoiceHoldBottomArc(curveRise: Self.bottomArcCurveRise)
                    .fill(
                        isSend
                            ? AnyShapeStyle(LinearGradient(
                                colors: [Color.white.opacity(0.94), Color.white.opacity(0.84)],
                                startPoint: .top,
                                endPoint: .bottom
                            ))
                            : AnyShapeStyle(Color(white: 0.18).opacity(0.78))
                    )
                    .overlay(
                        VoiceHoldBottomArcTopEdge(curveRise: Self.bottomArcCurveRise)
                            .stroke(Color.white.opacity(isSend ? 0.8 : 0.22), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(isSend ? 0.25 : 0.18), radius: 16, y: -4)

                Image(systemName: "waveform")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(isSend ? Color.black.opacity(0.75) : Color.white.opacity(0.4))
                    .padding(.top, Self.bottomArcCurveRise + 18)
            }
            .frame(height: Self.bottomArcHeight)
            .offset(y: isSend ? 0 : 12)
        }
    }
}

/// 长按录音居中波形：对两侧衰减加权，呈现中间高两边低的声波包络感
private struct HoldVoiceWaveView: View {
    let levels: [Float]
    let barColor: Color
    let barWidth: CGFloat
    let minHeight: CGFloat
    let maxHeight: CGFloat
    let dimmed: Bool

    var body: some View {
        let count = levels.count
        HStack(spacing: 3) {
            ForEach(levels.indices, id: \.self) { index in
                let normalized = count > 1 ? Double(index) / Double(count - 1) : 0.5
                // 中间权重 1.0、边缘 0.45，让波形呈现自然的声学鼓包
                let envelope = 0.45 + 0.55 * sin(normalized * .pi)
                let level = dimmed ? 0.12 : max(0.08, Double(levels[index]))
                let barHeight = minHeight + CGFloat(level * envelope) * (maxHeight - minHeight)
                Capsule()
                    .fill(barColor.opacity(dimmed ? 0.55 : 0.95))
                    .frame(width: barWidth, height: barHeight)
            }
        }
        .frame(height: maxHeight)
        .animation(DS.Motion.quick, value: levels)
    }
}

/// 微信式滑选大圆钮（带上方提示文字、选中放大与柔和阴影）
private struct HoldActionCircle<Content: View>: View {
    let isActive: Bool
    let activeFill: Color
    let activeForeground: Color
    let activeShadow: Color
    let size: CGFloat
    let activeScale: CGFloat
    let tiltDegrees: Double
    let hint: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: DS.Spacing.md) {
            Text(hint)
                .font(.footnote.weight(isActive ? .semibold : .regular))
                .foregroundStyle(Color.white.opacity(isActive ? 0.96 : 0.65))
                .lineLimit(1)
                .fixedSize()

            ZStack {
                if isActive {
                    Circle()
                        .fill(activeFill)
                        .shadow(color: activeShadow, radius: 16, y: 4)
                } else {
                    Circle()
                        .fill(Color(white: 0.18).opacity(0.82))
                        .glassEffect(.regular.tint(Color(white: 0.2).opacity(0.65)), in: .circle)
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(0.24), lineWidth: 0.75)
                        )
                        .shadow(color: Color.black.opacity(0.32), radius: 10, y: 4)
                }

                content()
                    .foregroundStyle(isActive ? activeForeground : Color.white.opacity(0.92))
            }
            .frame(width: size, height: size)
            .rotationEffect(.degrees(tiltDegrees))
            .scaleEffect(isActive ? activeScale : 1)
        }
    }
}

/// 气泡底部居中倒三角指示尾
private struct VoiceBubbleTail: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 底部大弧形发送底座形状
private struct VoiceHoldBottomArc: Shape {
    let curveRise: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: curveRise))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: curveRise),
            control: CGPoint(x: rect.midX, y: -curveRise)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 底部大弧形顶边高光线
private struct VoiceHoldBottomArcTopEdge: Shape {
    let curveRise: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: curveRise))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: curveRise),
            control: CGPoint(x: rect.midX, y: -curveRise)
        )
        return path
    }
}
