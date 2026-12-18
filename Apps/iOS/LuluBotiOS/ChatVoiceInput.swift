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
    /// 底部弧形底座高度（含底部安全区）
    private static let bottomArcHeight: CGFloat = 136
    /// 底部弧形顶部凸起高度
    private static let bottomArcCurveRise: CGFloat = 34
    /// 气泡与下方圆钮区之间的间距
    private static let bubbleToActionsSpacing: CGFloat = 56
    /// 圆钮区与底部弧形底座之间的间距
    private static let actionsToArcSpacing: CGFloat = 20

    let voice: VoiceInputController
    @Environment(\.colorScheme) private var colorScheme

    private var isActive: Bool { voice.isRecording && !voice.isTapRecording }
    private var zone: VoiceHold.Zone { voice.hold?.zone ?? .send }
    private var isDark: Bool { colorScheme == .dark }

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

    /// 从底边向上的大面积主题自适应阴影渐变：暗色用深黑、亮色用系统浅底，顶部保留透视、中下半屏压实突出操作区
    private var backdrop: some View {
        let base = isDark ? Color.black : Color(uiColor: .systemBackground)
        return LinearGradient(
            stops: [
                .init(color: base.opacity(0.08), location: 0.0),
                .init(color: base.opacity(0.42), location: 0.28),
                .init(color: base.opacity(0.82), location: 0.56),
                .init(color: base.opacity(0.96), location: 0.82),
                .init(color: base.opacity(0.98), location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .ignoresSafeArea()
    }

    /// 居中大号语音气泡：随滑选区域与明暗主题切换柔和协调的背景色、宽度与波形颜色
    private func voiceBubble(hold: VoiceHold) -> some View {
        let isCancel = zone == .cancel
        let isTranscribe = zone == .transcribe
        let width = isCancel ? Self.bubbleCancelWidth : Self.bubbleWidth
        let bubbleFill: Color = switch zone {
        case .send: BrandTheme.accent
        case .cancel: Color(uiColor: .systemRed)
        case .transcribe: isDark ? Color(white: 0.22) : Color(white: 0.92)
        }
        let barColor: Color = if isTranscribe {
            isDark ? Color.white.opacity(0.92) : BrandTheme.accent
        } else {
            .white
        }
        let timerColor: Color = if isTranscribe {
            isDark ? Color.white.opacity(0.65) : Color.secondary
        } else {
            Color.white.opacity(0.78)
        }
        let shadowColor: Color = if isTranscribe {
            Color.black.opacity(isDark ? 0.35 : 0.12)
        } else {
            bubbleFill.opacity(isDark ? 0.28 : 0.22)
        }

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
            .shadow(color: shadowColor, radius: 18, y: 6)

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
                activeTint: Color(uiColor: .systemRed),
                size: Self.actionButtonSize,
                activeScale: Self.actionActiveScale,
                hint: zone == .cancel ? L("松手取消", "Release to Cancel") : L("取消", "Cancel")
            ) {
                Image(systemName: "xmark")
                    .font(.title2.weight(.semibold))
            }

            Spacer()

            HoldActionCircle(
                isActive: zone == .transcribe,
                activeTint: BrandTheme.accent,
                size: Self.actionButtonSize,
                activeScale: Self.actionActiveScale,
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
        let activeGradient = isDark
            ? LinearGradient(colors: [Color(white: 0.94), Color(white: 0.86)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color(white: 0.90), Color(white: 0.84)], startPoint: .top, endPoint: .bottom)
        let inactiveFill = isDark ? Color(white: 0.20).opacity(0.92) : Color(white: 0.94).opacity(0.94)
        let iconColor: Color = if isSend {
            Color.black.opacity(0.75)
        } else {
            isDark ? Color.white.opacity(0.4) : Color.black.opacity(0.32)
        }
        return VStack(spacing: DS.Spacing.md) {
            Text(L("松开发送", "Release to Send"))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color.primary.opacity(isSend ? 0.9 : 0))

            ZStack(alignment: .top) {
                VoiceHoldBottomArc(curveRise: Self.bottomArcCurveRise)
                    .fill(isSend ? AnyShapeStyle(activeGradient) : AnyShapeStyle(inactiveFill))
                    .shadow(color: Color.black.opacity(isSend ? (isDark ? 0.25 : 0.12) : 0.08), radius: 16, y: -4)

                Image(systemName: "waveform")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(iconColor)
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

/// 微信式滑选大圆钮（标准 Liquid Glass 圆形玻璃按钮，选中态带色彩 tint 与放大）
private struct HoldActionCircle<Content: View>: View {
    let isActive: Bool
    let activeTint: Color
    let size: CGFloat
    let activeScale: CGFloat
    let hint: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(spacing: DS.Spacing.md) {
            Text(hint)
                .font(.footnote.weight(isActive ? .semibold : .regular))
                .foregroundStyle(Color.primary.opacity(isActive ? 0.95 : 0.65))
                .lineLimit(1)
                .fixedSize()

            content()
                .foregroundStyle(isActive ? .white : .primary)
                .frame(width: size, height: size)
                .glassEffect(isActive ? .regular.tint(activeTint) : .regular, in: .circle)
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

